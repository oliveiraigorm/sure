require "test_helper"

class PluggyAccount::Transactions::ProcessorTest < ActiveSupport::TestCase
  include EntriesTestHelper

  test "parse_transaction_amount negates bank account amounts" do
    p = PluggyAccount::Transactions::Processor.new(pluggy_accounts(:one))
    assert_equal(-100, p.send(:parse_transaction_amount, { "amount" => 100 }))
    assert_equal(50, p.send(:parse_transaction_amount, { "amount" => -50 }))
  end

  # Pluggy signs card transactions from the card ledger's side: a purchase is
  # positive and a bill payment or refund negative, which is already Sure's
  # positive-is-money-out convention.
  test "parse_transaction_amount keeps credit card amounts as Pluggy signs them" do
    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    p = PluggyAccount::Transactions::Processor.new(card)
    assert_equal(75, p.send(:parse_transaction_amount, { "amount" => 75, "type" => "DEBIT" }))
    assert_equal(-150, p.send(:parse_transaction_amount, { "amount" => -150, "type" => "CREDIT" }))
  end

  test "build_extra_metadata flags pending from status" do
    p = PluggyAccount::Transactions::Processor.new(pluggy_accounts(:one))
    pending = p.send(:build_extra_metadata, { "id" => "t1", "status" => "PENDING", "merchant" => "M", "category" => "C" })
    assert pending["pluggy"]["pending"]
    posted = p.send(:build_extra_metadata, { "id" => "t2", "status" => "POSTED" })
    refute posted["pluggy"]["pending"]
  end

  test "process imports each transaction with negated amount" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_transaction) { |**opts| recorded << opts; true }
    fake_account = OpenStruct.new(currency: "BRL", id: 1, entries: Entry.none)

    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(fake_account)
    acct.stubs(:raw_transactions_payload).returns([
      { "id" => "t1", "amount" => 100, "status" => "POSTED", "date" => "2026-01-01", "currencyCode" => "BRL", "description" => "Coffee" }
    ])
    PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)

    result = PluggyAccount::Transactions::Processor.new(acct).process
    assert_equal 1, recorded.size
    assert_equal(-100, recorded.first[:amount])
    assert_equal "pluggy", recorded.first[:source]
    assert_equal "t1", recorded.first[:external_id]
  end

  test "a foreign-currency card purchase is booked at the amount charged in the account currency" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_transaction) { |**opts| recorded << opts; true }

    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    card.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1, entries: Entry.none))
    card.stubs(:raw_transactions_payload).returns([
      { "id" => "t-usd", "amount" => 1, "amountInAccountCurrency" => 5.95, "currencyCode" => "USD", "type" => "DEBIT",
        "status" => "POSTED", "date" => "2026-11-26", "description" => "Github" },
      { "id" => "t-brl", "amount" => 20, "amountInAccountCurrency" => nil, "currencyCode" => "BRL", "type" => "DEBIT",
        "status" => "POSTED", "date" => "2026-11-26", "description" => "Padaria" }
    ])
    PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)

    PluggyAccount::Transactions::Processor.new(card).process

    usd = recorded.find { |r| r[:external_id] == "t-usd" }
    assert_equal 5.95.to_d, usd[:amount].to_d
    assert_equal "BRL", usd[:currency]
    assert_equal "USD", usd[:extra]["pluggy"]["fx_from"]
    assert_equal "1.0", usd[:extra]["pluggy"]["fx_amount"]

    brl = recorded.find { |r| r[:external_id] == "t-brl" }
    assert_equal 20.to_d, brl[:amount].to_d
    assert_equal "BRL", brl[:currency]
    assert_nil brl[:extra]["pluggy"]["fx_from"]
  end

  test "a pending card transaction already on a bill is not pending" do
    card = pluggy_accounts(:one)
    card.account_type = "CREDIT"
    p = PluggyAccount::Transactions::Processor.new(card)

    on_bill = p.send(:build_extra_metadata, { "id" => "c1", "status" => "PENDING", "creditCardMetadata" => { "billPostDate" => "2026-12-03" } })
    refute on_bill["pluggy"]["pending"]

    authorization = p.send(:build_extra_metadata, { "id" => "c2", "status" => "PENDING", "creditCardMetadata" => {} })
    assert authorization["pluggy"]["pending"]
  end

  test "a pending bank transaction stays pending" do
    p = PluggyAccount::Transactions::Processor.new(pluggy_accounts(:one))
    assert p.send(:build_extra_metadata, { "id" => "b1", "status" => "PENDING" })["pluggy"]["pending"]
  end

  test "pending transactions follow the instance's setting, which PLUGGY_INCLUDE_PENDING overrides" do
    imported = ->(setting:, env: nil) do
      recorded = []
      fake_adapter = Object.new
      fake_adapter.define_singleton_method(:import_transaction) { |**opts| recorded << opts[:external_id]; true }
      acct = pluggy_accounts(:one)
      acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", id: 1, entries: Entry.none))
      acct.stubs(:raw_transactions_payload).returns([
        { "id" => "posted", "amount" => 10, "status" => "POSTED", "date" => "2026-01-01" },
        { "id" => "pending", "amount" => 5, "status" => "PENDING", "date" => "2026-01-02" }
      ])
      PluggyAccount::Transactions::Processor.any_instance.stubs(:import_adapter).returns(fake_adapter)
      Setting.stubs(:syncs_include_pending).returns(setting)
      ClimateControl.modify(PLUGGY_INCLUDE_PENDING: env) do
        Rails.configuration.x.pluggy.include_pending = env.nil? || env != "0"
        PluggyAccount::Transactions::Processor.new(acct).process
      end
      recorded
    ensure
      Rails.configuration.x.pluggy.include_pending = true
    end

    assert_equal %w[posted pending], imported.call(setting: true)
    assert_equal %w[posted], imported.call(setting: false)
    assert_equal %w[posted pending], imported.call(setting: false, env: "1")
    assert_equal %w[posted], imported.call(setting: true, env: "0")
  end

  # Sofisa, through Pluggy, gave two Pix it had already delivered new ids the
  # next day and stopped returning the old ones; the import added both again.
  test "a transaction Pluggy gives a new id takes over the entry its old id made" do
    account = accounts(:depository)
    pix = create_transaction(account: account, date: Date.new(2026, 12, 8), amount: -2000, currency: "USD",
      name: "Pix Caixa → Sofisa", external_id: "old-pix", source: "pluggy", user_modified: true)
    pix.transaction.update!(extra: { "pluggy" => { "id" => "old-pix", "pending" => false } })

    imported = process_payload(account, [
      { "id" => "new-pix", "amount" => 2000, "status" => "POSTED", "date" => "2026-12-08T09:10:38.420Z",
        "currencyCode" => "USD", "description" => "PIX RECEBIDO" }
    ])

    assert_equal 1, account.entries.where(source: "pluggy", amount: -2000).count
    pix.reload
    assert_equal "new-pix", pix.external_id
    assert_equal "Pix Caixa → Sofisa", pix.name
    assert_equal %w[old-pix], pix.transaction.extra["pluggy"]["replaced_ids"]
    assert_equal "new-pix", pix.transaction.extra["pluggy"]["id"]
    assert_equal 1, imported
  end

  test "two reissued transactions of the same amount each take over one old entry" do
    account = accounts(:depository)
    first = create_transaction(account: account, date: Date.new(2026, 12, 8), amount: -20, currency: "USD", external_id: "old-1", source: "pluggy")
    second = create_transaction(account: account, date: Date.new(2026, 12, 9), amount: -20, currency: "USD", external_id: "old-2", source: "pluggy")

    process_payload(account, [
      { "id" => "new-1", "amount" => 20, "status" => "POSTED", "date" => "2026-12-08", "currencyCode" => "USD" },
      { "id" => "new-2", "amount" => 20, "status" => "POSTED", "date" => "2026-12-09", "currencyCode" => "USD" }
    ])

    assert_equal "new-1", first.reload.external_id
    assert_equal "new-2", second.reload.external_id
    assert_equal 2, account.entries.where(source: "pluggy", amount: -20).count
  end

  test "an entry is not taken over when its id is still fetched, it differs in amount or date, it is outside the fetched dates, or it is pending" do
    account = accounts(:depository)
    still_fetched = create_transaction(account: account, date: Date.new(2026, 12, 8), amount: -50, currency: "USD", external_id: "kept", source: "pluggy")
    other_amount = create_transaction(account: account, date: Date.new(2026, 12, 8), amount: -51, currency: "USD", external_id: "gone-a", source: "pluggy")
    too_far = create_transaction(account: account, date: Date.new(2026, 12, 1), amount: -52, currency: "USD", external_id: "gone-b", source: "pluggy")
    before_window = create_transaction(account: account, date: Date.new(2026, 11, 1), amount: -53, currency: "USD", external_id: "gone-c", source: "pluggy")
    pending = create_transaction(account: account, date: Date.new(2026, 12, 9), amount: -55, currency: "USD", external_id: "gone-d", source: "pluggy")
    pending.transaction.update!(extra: { "pluggy" => { "id" => "gone-d", "pending" => true } })

    process_payload(account, [
      { "id" => "kept", "amount" => 50, "status" => "POSTED", "date" => "2026-11-02", "currencyCode" => "USD" },
      { "id" => "new-50", "amount" => 50, "status" => "POSTED", "date" => "2026-12-08", "currencyCode" => "USD" },
      { "id" => "new-51", "amount" => 50.5, "status" => "POSTED", "date" => "2026-12-08", "currencyCode" => "USD" },
      { "id" => "new-52", "amount" => 52, "status" => "POSTED", "date" => "2026-12-08", "currencyCode" => "USD" },
      { "id" => "new-53", "amount" => 53, "status" => "POSTED", "date" => "2026-11-02", "currencyCode" => "USD" },
      { "id" => "new-55", "amount" => 55, "status" => "POSTED", "date" => "2026-12-08", "currencyCode" => "USD" }
    ])

    assert_equal "kept", still_fetched.reload.external_id
    assert_equal "gone-a", other_amount.reload.external_id
    assert_equal "gone-b", too_far.reload.external_id
    assert_equal "gone-c", before_window.reload.external_id
    assert_equal "gone-d", pending.reload.external_id
  end

  private

    def process_payload(account, payload)
      pluggy_account = pluggy_accounts(:one)
      pluggy_account.stubs(:current_account).returns(account)
      pluggy_account.stubs(:raw_transactions_payload).returns(payload)
      Setting.stubs(:syncs_include_pending).returns(false)
      PluggyAccount::Transactions::Processor.new(pluggy_account).process[:imported]
    end
end
