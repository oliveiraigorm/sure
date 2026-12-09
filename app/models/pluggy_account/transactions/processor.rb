# frozen_string_literal: true

class PluggyAccount::Transactions::Processor
  include PluggyAccount::DataHelpers
  include PluggyTransactionHash

  # How far apart the dates Pluggy gives a transaction under its old and its
  # new id may be. See #adopt_reissued_ids.
  REISSUE_DATE_WINDOW = 3

  attr_reader :pluggy_account

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  def process
    unless pluggy_account.raw_transactions_payload.present?
      Rails.logger.info "PluggyAccount::Transactions::Processor - No transactions in raw_transactions_payload for pluggy_account #{pluggy_account.id}"
      return { success: true, total: 0, imported: 0, failed: 0, errors: [] }
    end

    transactions = pluggy_account.raw_transactions_payload
    transactions = transactions.reject { |transaction| transaction.is_a?(Hash) && pending?(transaction.with_indifferent_access) } unless pending_enabled?
    total_count = transactions.count
    Rails.logger.info "PluggyAccount::Transactions::Processor - Processing #{total_count} transactions for pluggy_account #{pluggy_account.id}"

    adopt_reissued_ids(transactions)

    imported_count = 0
    failed_count = 0
    errors = []

    # Each entry is processed inside a transaction, but to avoid locking up the DB when
    # there are hundreds or thousands of transactions, we process them individually.
    transactions.each_with_index do |transaction_data, index|
      begin
        result = process_transaction(transaction_data)

        if result.nil?
          # Transaction was skipped (e.g., no linked account or blank external_id)
          failed_count += 1
          transaction_id = transaction_data.try(:[], :id) || transaction_data.try(:[], "id") || "unknown"
          errors << { index: index, transaction_id: transaction_id, error: "Skipped" }
        else
          imported_count += 1
        end
      rescue ArgumentError => e
        # Validation error - log and continue
        failed_count += 1
        transaction_id = transaction_data.try(:[], :id) || transaction_data.try(:[], "id") || "unknown"
        error_message = "Validation error: #{e.message}"
        Rails.logger.error "PluggyAccount::Transactions::Processor - #{error_message} (transaction #{transaction_id})"
        errors << { index: index, transaction_id: transaction_id, error: error_message }
      rescue => e
        # Unexpected error - log with full context and continue
        failed_count += 1
        transaction_id = transaction_data.try(:[], :id) || transaction_data.try(:[], "id") || "unknown"
        error_message = "#{e.class}: #{e.message}"
        Rails.logger.error "PluggyAccount::Transactions::Processor - Error processing transaction #{transaction_id}: #{error_message}"
        Rails.logger.error e.backtrace.join("\n")
        errors << { index: index, transaction_id: transaction_id, error: error_message }
      end
    end

    result = {
      success: failed_count == 0,
      total: total_count,
      imported: imported_count,
      failed: failed_count,
      errors: errors
    }

    if failed_count > 0
      Rails.logger.warn "PluggyAccount::Transactions::Processor - Completed with #{failed_count} failures out of #{total_count} transactions"
    else
      Rails.logger.info "PluggyAccount::Transactions::Processor - Successfully processed #{imported_count} transactions"
    end

    result
  end

  private

    def account
      @pluggy_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def process_transaction(transaction_data)
      return nil unless account.present?

      data = transaction_data.with_indifferent_access

      # Extract transaction fields from the provider's API response
      external_id = (data[:id] || data[:transaction_id]).to_s
      return nil if external_id.blank?

      fx = foreign_operation(data)
      amount, currency = booked_amount_and_currency(data, fx)
      return nil if amount.nil?

      date = transaction_date(data)
      return nil if date.nil?

      name = data[:name] || data[:description] || data[:merchant_name] || "Transaction"

      # Build provider-specific metadata for transaction.extra
      extra = build_extra_metadata(data)
      extra["pluggy"].merge!("fx_from" => fx[:currency], "fx_amount" => fx[:amount].to_s) if fx

      # debug (not info): this fires per-transaction on every sync, so info-level
      # would flood the log, and amount is financial PII — keep the trace at debug
      # and log only the external_id + date identifiers, not the amount.
      Rails.logger.debug "PluggyAccount::Transactions::Processor - Importing transaction: id=#{external_id} date=#{date}"

      # Use ProviderImportAdapter for proper deduplication via external_id + source
      import_adapter.import_transaction(
        external_id: external_id,
        amount: amount,
        currency: currency,
        date: date,
        name: name[0..254], # Limit to 255 chars
        source: "pluggy",
        extra: extra
      )
    end

    # A purchase in another currency carries the operation's amount and
    # currency plus `amountInAccountCurrency`, the figure the account (e.g. a
    # BRL card bill) is actually charged. Book that one in the account's
    # currency and keep the operation's in extra, as Monobank does.
    def booked_amount_and_currency(data, fx = foreign_operation(data))
      amount = parse_transaction_amount(fx ? data.merge(amount: fx[:account_amount]) : data)
      currency = fx ? account.currency : extract_currency(data, fallback: account.currency)
      [ amount, currency ]
    end

    def transaction_date(data)
      parse_date(data[:date] || data[:transaction_date] || data[:posted_at])
    end

    def transaction_id(data)
      (data[:id] || data[:transaction_id]).to_s.presence
    end

    # Some institutions (Sofisa, for one) give a transaction Pluggy has already
    # delivered a new id on a later fetch, and stop returning the old one.
    # Imported as is, it would become a second entry beside the first, and the
    # account's history and transfers would count it twice. So an id the
    # account does not know yet takes over the Pluggy entry it replaces: one
    # with the same amount and currency, dated at most REISSUE_DATE_WINDOW days
    # apart, whose own id this fetch no longer returns although its date is
    # inside the fetched dates. The import then finds that entry under the new
    # id, so it keeps what the user gave it (name, category, transfer,
    # exclusion) and is updated from the new data as usual. Each old entry is
    # taken at most once, nearest date first.
    #
    # Pending entries are left to the import adapter's pending→posted matching.
    def adopt_reissued_ids(transactions)
      return if account.nil?

      fetched = Array(pluggy_account.raw_transactions_payload).filter_map do |t|
        t.with_indifferent_access if t.is_a?(Hash)
      end
      fetched_ids = fetched.filter_map { |data| transaction_id(data) }
      first_date = fetched.filter_map { |data| transaction_date(data) }.min
      return if first_date.nil?

      incoming = transactions.filter_map do |t|
        next unless t.is_a?(Hash)

        data = t.with_indifferent_access
        id = transaction_id(data)
        date = transaction_date(data)
        amount, currency = booked_amount_and_currency(data)
        { id: id, date: date, amount: amount, currency: currency } if id && date && amount
      end
      known_ids = account.entries.where(source: "pluggy", external_id: incoming.map { |t| t[:id] }).pluck(:external_id)
      incoming.reject! { |t| known_ids.include?(t[:id]) }
      return if incoming.empty?

      vanished = account.entries
        .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
        .where(source: "pluggy")
        .where(entries: { date: first_date.. })
        .where.not(external_id: fetched_ids)
        .where.not(Transaction.pending_sql("transactions"))
        .to_a
      return if vanished.empty?

      incoming.sort_by { |t| t[:date] }.each do |t|
        old = vanished
          .select { |e| e.amount == t[:amount] && e.currency == t[:currency] && (e.date - t[:date]).abs <= REISSUE_DATE_WINDOW }
          .min_by { |e| [ (e.date - t[:date]).abs, e.created_at ] }
        next unless old

        vanished.delete(old)
        adopt_id(old, t[:id])
      end
    end

    def adopt_id(entry, new_id)
      old_id = entry.external_id
      extra = (entry.transaction.extra || {}).deep_dup
      pluggy = (extra["pluggy"] ||= {})
      pluggy["id"] = new_id
      pluggy["replaced_ids"] = (Array(pluggy["replaced_ids"]) + [ old_id ]).uniq

      Entry.transaction do
        entry.transaction.update!(extra: extra)
        entry.update!(external_id: new_id)
      end
      Rails.logger.info "PluggyAccount::Transactions::Processor - Pluggy gave transaction #{old_id} the new id #{new_id}; entry #{entry.id} follows it"
    end

    def parse_transaction_amount(data)
      data = data.with_indifferent_access
      amount = parse_decimal(data[:amount])
      return nil if amount.nil?

      # Sure: positive = money out. Pluggy signs bank transactions from the
      # account holder's side (positive = money in), so those are negated, but
      # signs credit card transactions from the card ledger's side (positive =
      # a new charge, negative = a payment or refund), which already matches
      # Sure. See https://docs.pluggy.ai/docs/transactions.
      credit_card? ? amount : -amount
    end

    # Whether pending transactions are imported: PLUGGY_INCLUDE_PENDING when
    # set, else the instance's "include pending transactions" setting, as for
    # SimpleFIN.
    def pending_enabled?
      if ENV["PLUGGY_INCLUDE_PENDING"].present?
        Rails.configuration.x.pluggy.include_pending
      else
        Setting.syncs_include_pending
      end
    end

    # Pluggy keeps a card's open-bill purchases and future installments
    # PENDING until the bill closes, yet each already carries the bill it posts
    # to (creditCardMetadata.billPostDate) and keeps its id when it posts. They
    # are real spending, so only a card transaction with no bill yet (a bare
    # authorization) stays pending; otherwise budgets would miss the open bill.
    def pending?(data)
      return false unless data[:status].to_s.upcase == "PENDING"
      return true unless credit_card?

      data.dig(:creditCardMetadata, :billPostDate).blank?
    end

    def credit_card?
      pluggy_account.account_type.to_s.downcase.include?("credit")
    end

    def build_extra_metadata(data)
      data = data.with_indifferent_access
      merchant = data[:merchant]
      merchant = merchant[:name] if merchant.is_a?(Hash)

      {
        "pluggy" => {
          "id" => data[:id]&.to_s,
          "pending" => pending?(data),
          "merchant" => merchant,
          "category" => data[:category]
        }.compact
      }
    end

    # The operation's currency and amount when it differs from the account's
    # and Pluggy reports what the account was charged; nil otherwise, in which
    # case the entry keeps the operation's own amount and currency.
    def foreign_operation(data)
      operation_currency = extract_currency(data)
      return if operation_currency.blank? || account.currency.blank? || operation_currency == account.currency.to_s.upcase

      account_amount = parse_decimal(data[:amountInAccountCurrency])
      return if account_amount.nil?

      { currency: operation_currency, amount: parse_decimal(data[:amount]), account_amount: account_amount }
    end

    # Override DataHelpers#extract_currency to honor Pluggy's `currencyCode`
    # (Pluggy returns `currencyCode`, not `currency`).
    def extract_currency(data, fallback: nil)
      data = data.with_indifferent_access
      code = data[:currencyCode] || data[:currency]
      code = code[:code] if code.is_a?(Hash)
      return fallback if code.blank?
      code.to_s.upcase
    end
end
