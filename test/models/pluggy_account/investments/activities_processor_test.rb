require "test_helper"

class PluggyAccount::Investments::ActivitiesProcessorTest < ActiveSupport::TestCase
  setup do
    @pluggy_item = pluggy_items(:one)
    @family = @pluggy_item.family
    @container = @pluggy_item.pluggy_accounts.create!(account_id: "synthetic-investment-#{@pluggy_item.id}", name: "Investments", account_type: "investment", currency: "BRL")
    @account = @family.accounts.create!(name: "Nubank · Investimentos", balance: 0, currency: "BRL", accountable: Investment.new)
    AccountProvider.create!(account: @account, provider: @container)
    @container.update!(raw_holdings_payload: [
      { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "quantity" => 0, "value" => 1.1 }
    ])
  end

  test "a purchase and a redemption become trades whose cash comes in and goes out" do
    @container.update!(raw_activities_payload: [
      movement("buy-1", "BUY", date: "2026-01-14", quantity: 1000, value: 1.0, amount: 1000, net: 1000),
      movement("sell-1", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080, expenses: { "incomeTax" => 18, "iof" => 2 })
    ])

    process

    buy = trade_entry("buy-1")
    assert_equal 1000, buy.trade.qty
    assert_equal 1, buy.trade.price
    assert_equal 1000, buy.amount
    assert_equal "Buy", buy.trade.investment_activity_label
    assert_equal "CDB Banco", buy.name
    assert_equal "PLUGGY:INV-CDB:#{@container.pluggy_item_id.delete("-").first(12).upcase}", buy.trade.security.ticker
    assert buy.trade.security.offline?, "fixed income has no market quote to fetch"

    sell = trade_entry("sell-1")
    assert_equal(-1000, sell.trade.qty)
    assert_equal(-1080, sell.amount, "a redemption books what reached the holder")
    assert_equal 20, sell.trade.fee, "the income tax and IOF withheld are the trade's fee"

    assert_equal [ -1000, 1080 ], cash_entries.map(&:amount)
    assert_equal %w[Contribution Withdrawal], cash_entries.map { |entry| entry.transaction.investment_activity_label }
    assert_equal %w[investment_contribution funds_movement], cash_entries.map { |entry| entry.transaction.kind },
                 "a contribution as any provider's; a redemption, which always goes to an account, never as spending"
    assert_equal 0, @account.entries.sum(:amount), "the account's cash nets to zero"
  end

  test "a movement without units is counted in the position's units, at its own or the position's unit price" do
    @container.update!(raw_activities_payload: [
      movement("buy-1", "BUY", date: "2026-01-14", value: 1.0, amount: 1000, net: 1000),
      movement("amort-1", "AMORTIZATION", date: "2026-03-01", amount: 55, net: 55)
    ])

    process

    assert_equal [ 1000, 1 ], [ trade_entry("buy-1").trade.qty, trade_entry("buy-1").trade.price ]
    amortization = trade_entry("amort-1").trade
    assert_equal [ -50, BigDecimal("1.1") ], [ amortization.qty, amortization.price ], "55 at the 1.10 a unit is worth now, not one unit at 55"
  end

  test "a redemption corrected to withhold nothing clears the fee it had" do
    @container.update!(raw_activities_payload: [ movement("sell-1", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080) ])
    process
    assert_equal 20, trade_entry("sell-1").trade.fee

    @container.update!(raw_activities_payload: [ movement("sell-1", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1100) ])
    process
    assert_equal 0, trade_entry("sell-1").trade.fee
  end

  test "a purchase whose trade fails leaves no contribution behind" do
    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2026-01-14", quantity: 1000, value: 1.0, amount: 1000, net: 1000) ])
    Account::ProviderImportAdapter.any_instance.stubs(:import_trade).raises(ActiveRecord::RecordInvalid)

    counts = process

    assert_equal 1, counts[:failed]
    assert_empty cash_entries
  end

  test "interest, tax and transfers are not imported" do
    @container.update!(raw_activities_payload: [
      movement("int-1", "INTEREST", date: "2026-07-01", quantity: 0.5, value: 20, amount: 10, net: 10),
      movement("tax-1", "TAX", date: "2026-07-01", amount: 3, net: 3),
      movement("trf-1", "TRANSFER", date: "2026-07-01", amount: 5, net: 5)
    ])

    result = process

    assert_equal({ trades: 0, skipped: 3, failed: 0 }, result)
    assert_empty @account.entries.where(entryable_type: %w[Trade Transaction])
  end

  test "a purchase whose money leaves the position is not imported" do
    coupon = movement("coupon-1", "BUY", date: "2026-01-02", quantity: 2.73, value: 100, amount: 273, net: 273).merge("movementType" => "DEBIT")
    @container.update!(raw_activities_payload: [ coupon ])

    result = process

    assert_equal({ trades: 0, skipped: 1, failed: 0 }, result)
    assert_empty @account.entries.where(entryable_type: %w[Trade Transaction])
  end

  test "a movement keeps the calendar date Pluggy sends, whatever the time zone" do
    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2026-02-18", quantity: 10, value: 1.0, amount: 10, net: 10) ])

    Time.use_zone("America/Sao_Paulo") { process }

    assert_equal [ Date.new(2026, 2, 18) ], @account.entries.distinct.pluck(:date)
  end

  test "a movement with a time of day falls on the family's local day" do
    late = movement("buy-1", "BUY", date: "2026-02-18", quantity: 10, value: 1.0, amount: 10, net: 10).merge("date" => "2026-02-19T02:00:00.000Z")
    @container.update!(raw_activities_payload: [ late ])

    Time.use_zone("America/Sao_Paulo") { process }

    assert_equal [ Date.new(2026, 2, 18) ], @account.entries.distinct.pluck(:date)
  end

  test "processing the same movements again changes nothing" do
    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2026-01-14", quantity: 10, value: 1.0, amount: 10, net: 10) ])

    2.times { process }

    assert_equal 2, @account.entries.count
  end

  test "a movement of an investment Pluggy no longer lists, or without its investment, is skipped" do
    @container.update!(raw_activities_payload: [
      movement("gone-1", "BUY", date: "2026-01-14", amount: 10, net: 10).merge("investmentId" => "inv-gone"),
      movement("untagged-1", "BUY", date: "2026-01-14", amount: 10, net: 10).except("investmentId")
    ])

    assert_no_difference "Entry.count" do
      process
    end
  end

  test "a fixed-income title reapplied the same day books its two trades and no cash" do
    reapplication_payload
    process

    assert_equal(-1080, trade_entry("sell-old").amount)
    new_buy = trade_entry("buy-new")
    assert_equal 1080, new_buy.amount
    assert_equal "Reinvestment", new_buy.trade.investment_activity_label
    assert_empty cash_entries, "no money left the bank"
    assert_equal 0, @account.entries.sum(:amount)
  end

  test "a reapplication removes the cash an earlier sync booked for its sides, unless the user worked on it" do
    @container.update!(raw_activities_payload: [ movement("sell-old", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080) ])
    process
    assert_equal [ "sell-old:out" ], cash_entries.map(&:external_id)

    reapplication_payload
    process
    assert_empty cash_entries

    @container.update!(raw_activities_payload: [ movement("sell-old", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080) ])
    process
    cash_entries.first.update!(notes: "resgate do CDB")

    reapplication_payload
    process
    assert_equal %w[buy-new:in sell-old:out], cash_entries.map(&:external_id).sort, "the user's note keeps the pair's cash, both sides"
    assert_equal "Buy", trade_entry("buy-new").trade.investment_activity_label
    assert_equal 0, @account.entries.sum(:amount), "no side is left alone"
  end

  test "a category the user locked on one side's cash keeps both sides' cash" do
    @container.update!(raw_activities_payload: [ movement("sell-old", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080) ])
    process
    withdrawal = cash_entries.sole
    withdrawal.transaction.update!(category: categories(:income))
    withdrawal.transaction.lock_attr!(:category_id)

    reapplication_payload
    process

    assert_equal %w[buy-new:in sell-old:out], cash_entries.map(&:external_id).sort
    assert_equal 0, @account.entries.sum(:amount)
  end

  test "two applications that could each be the reapplication pair with neither" do
    reapplication_payload(extra_buy: true)
    process

    assert_equal %w[buy-new:in buy-twin:in sell-old:out], cash_entries.map(&:external_id).sort
    assert_equal "Buy", trade_entry("buy-new").trade.investment_activity_label
  end

  test "a redemption that leaves the position open is no reapplication" do
    reapplication_payload
    @container.update!(raw_holdings_payload: @container.raw_holdings_payload.map { |inv| inv["id"] == "inv-cdb" ? inv.merge("quantity" => 500, "balance" => 550, "status" => "ACTIVE") : inv })
    process

    assert_equal %w[buy-new:in sell-old:out], cash_entries.map(&:external_id).sort
  end

  test "a fixed-income position Pluggy sends no purchase for gets one on the day and for the amount it reports" do
    bought_without_history
    process

    buy = trade_entry("synthetic-inv-cdb")
    assert_equal Date.new(2025, 11, 3), buy.date
    assert_equal 5000, buy.trade.qty
    assert_equal 10, buy.trade.price
    assert_equal 50000, buy.amount
    assert buy.trade.extra.dig("pluggy", "synthetic")
    contribution = cash_entries.sole
    assert_equal "synthetic-inv-cdb:in", contribution.external_id
    assert_equal(-50000, contribution.amount)
    assert contribution.transaction.extra.dig("pluggy", "synthetic")
    assert_equal 0, @account.entries.sum(:amount)

    assert_no_difference "Entry.count" do
      process
    end
  end

  test "no purchase is made up from an incomplete snapshot, beside Pluggy's own trades, or for a position with a redemption" do
    bought_without_history
    @container.update!(activities_fetch_pending: false)
    assert_no_difference("Entry.count") { process }

    @container.update!(activities_fetch_pending: true, raw_activities_payload: [ movement("sell-1", "SELL", date: "2026-07-22", quantity: 10, value: 11, amount: 110, net: 110) ])
    process
    assert_nil @account.entries.find_by(external_id: "synthetic-inv-cdb")

    @container.update!(raw_activities_payload: [])
    process
    assert_nil @account.entries.find_by(external_id: "synthetic-inv-cdb"), "Pluggy's SELL trade from an earlier sync is enough"
  end

  test "the first real purchase takes the synthetic one's place, keeping its entries" do
    bought_without_history
    process
    trade_id = trade_entry("synthetic-inv-cdb").id
    cash_id = cash_entries.sole.id

    @container.update!(raw_activities_payload: [
      movement("buy-2", "BUY", date: "2026-01-10", quantity: 100, value: 10.5, amount: 1050, net: 1050),
      movement("buy-1", "BUY", date: "2025-11-03", quantity: 5000, value: 10, amount: 50000, net: 50000)
    ])
    process

    assert_equal trade_id, trade_entry("buy-1").id
    assert_equal cash_id, @account.entries.find_by!(external_id: "buy-1:in").id
    assert_empty @account.entries.where("external_id LIKE 'synthetic-%'")
    assert_equal [ -50000, -1050 ], cash_entries.map(&:amount)
  end

  test "a synthetic contribution already in a transfer keeps its amount when the real purchase differs" do
    bought_without_history
    process
    checking = @family.accounts.create!(name: "Conta", balance: 0, currency: "BRL", accountable: Depository.new)
    outflow = checking.entries.create!(name: "Aplicação", date: Date.new(2025, 11, 3), amount: 50000, currency: "BRL", entryable: Transaction.new)
    Transfer.create!(inflow_transaction: cash_entries.sole.transaction, outflow_transaction: outflow.transaction, status: "confirmed")

    @container.update!(raw_activities_payload: [ movement("buy-1", "BUY", date: "2025-11-03", quantity: 5000, value: 10.01, amount: 50050, net: 50050) ])
    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy").count }, +1 do
      process
    end

    assert_equal(-50000, @account.entries.find_by!(external_id: "buy-1:in").amount)
    assert_equal 50050, trade_entry("buy-1").amount
  end

  test "movements before the connection's history start are not imported, and what was held then opens the position" do
    history_payload

    process

    opening = trade_entry("opening-inv-cdb")
    assert_equal Date.new(2026, 9, 14), opening.date
    assert_equal 600, opening.trade.qty, "bought 1000, sold 400 before the start"
    assert_operator opening.trade.price, :>, 1.0
    assert_operator opening.trade.price, :<, 1.2
    assert_in_delta opening.trade.qty * opening.trade.price, opening.amount, 0.001
    assert_not @account.entries.exists?(external_id: %w[buy-old sell-old buy-old:in sell-old:out])
    assert_equal(-100, trade_entry("sell-new").trade.qty)
    assert_equal [ "sell-new:out" ], cash_entries.map(&:external_id), "the opening position moves no cash"

    assert_no_difference("Entry.count") { process }
  end

  test "a position held at the start with no movement since keeps the hand-kept history flat, only with its opening trade" do
    hand_kept_history
    travel_to Time.zone.local(2026, 12, 15, 12) do
      held_payload
      sync_investments

      assert_equal Date.new(2026, 9, 14), trade_entry("opening-inv-cdb").date
      assert_equal [ 650 ], hand_kept_balances, "flat between the hand-typed points"

      trade_entry("opening-inv-cdb").destroy!
      sync_investments # no longer a full snapshot, so it is not booked again
      assert_operator hand_kept_balances.size, :>, 1, "without it the position reaches back over them"
    end
  end

  test "a position with movements on both sides of the start keeps the hand-kept history flat" do
    hand_kept_history
    travel_to Time.zone.local(2026, 12, 15, 12) do
      history_payload
      sync_investments

      assert_equal [ 650 ], hand_kept_balances
    end
  end

  test "a listed share held at the start opens with the units left by the later movements" do
    security = Security.create!(ticker: "TEST3", exchange_operating_mic: "BVMF", name: "Test share")
    Security::Resolver.any_instance.stubs(:resolve).returns(security)
    @pluggy_item.update!(sync_start_date: "2026-09-15")
    @container.update!(activities_fetch_pending: true, raw_holdings_payload: [
      { "id" => "inv-cdb", "name" => "Test share", "code" => "TEST3", "type" => "EQUITY", "currencyCode" => "BRL", "quantity" => 120, "value" => 12, "balance" => 1440, "amount" => 1440 }
    ], raw_activities_payload: [
      movement("buy-old", "BUY", date: "2026-02-10", quantity: 100, value: 10, amount: 1000, net: 1000),
      movement("buy-new", "BUY", date: "2026-11-10", quantity: 20, value: 11, amount: 220, net: 220)
    ])

    process

    opening = trade_entry("opening-inv-cdb")
    assert_equal [ 100, security ], [ opening.trade.qty, opening.trade.security ]
    assert_equal 20, trade_entry("buy-new").trade.qty
    assert_equal [ "buy-new:in" ], cash_entries.map(&:external_id)
  end

  test "a position bought after the start, or sold out before it, has no opening trade" do
    held_payload
    @container.update!(raw_holdings_payload: [ @container.raw_holdings_payload.first.merge("purchaseDate" => "2026-11-03T03:00:00.000Z") ],
      raw_activities_payload: [ movement("buy-new", "BUY", date: "2026-11-03", quantity: 500, value: 1.0, amount: 500, net: 500) ])
    process
    assert_equal [ "buy-new" ], trade_ids

    @container.update!(raw_holdings_payload: [ { "id" => "inv-gone", "name" => "CDB", "type" => "FIXED_INCOME", "currencyCode" => "BRL", "quantity" => 0, "value" => 1.1, "status" => "TOTAL_WITHDRAWAL" } ],
      raw_activities_payload: [ movement("buy-gone", "BUY", date: "2026-01-14", quantity: 10, value: 1.0, amount: 10, net: 10).merge("investmentId" => "inv-gone") ])
    process
    assert_equal [ "buy-new" ], trade_ids
  end

  test "an incomplete snapshot books no opening trade" do
    held_payload
    @container.update!(activities_fetch_pending: false)

    assert_no_difference("Entry.count") { process }
  end

  test "Pluggy trades already booked before the start are kept and stand in for the opening one until removed" do
    history_payload(start: nil)
    process
    @pluggy_item.update!(sync_start_date: "2026-09-15")
    @container.reload

    assert_no_difference("Entry.count") { process }

    @account.entries.where(source: "pluggy", date: ...Date.new(2026, 9, 15)).find_each(&:destroy!)
    process
    assert_equal 600, trade_entry("opening-inv-cdb").trade.qty
  end

  test "a Pluggy trade on the eve of the start also stands in for the opening one" do
    @container.update!(activities_fetch_pending: true, raw_activities_payload: [
      movement("buy-eve", "BUY", date: "2026-09-14", quantity: 500, value: 1.0, amount: 500, net: 500)
    ], raw_holdings_payload: [ { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "currencyCode" => "BRL", "quantity" => 500, "value" => 1.1 } ])
    process
    @pluggy_item.update!(sync_start_date: "2026-09-15")
    @container.reload

    assert_no_difference("Entry.count") { process }
  end

  private

    def held_payload
      @pluggy_item.update!(sync_start_date: "2026-09-15")
      @container.update!(activities_fetch_pending: true, raw_holdings_payload: [
        { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "status" => "ACTIVE",
          "quantity" => 500, "value" => 1.4, "balance" => 700, "amount" => 700, "amountOriginal" => 500, "purchaseDate" => "2026-01-14T03:00:00.000Z" }
      ], raw_activities_payload: [
        movement("buy-old", "BUY", date: "2026-01-14", quantity: 500, value: 1.0, amount: 500, net: 500)
      ])
    end

    # An account kept by hand until the start: a purchase between two typed
    # balances, the second on the eve of the start.
    def hand_kept_history
      @account.entries.create!(name: "Purchase", date: "2026-05-20", amount: -650, currency: "BRL", entryable: Transaction.new)
      [ [ "2026-04-10", 0 ], [ "2026-09-14", 650 ] ].each do |date, amount|
        @account.entries.create!(name: "Balance", date: date, amount: amount, currency: "BRL", entryable: Valuation.new(kind: "reconciliation"))
      end
    end

    def sync_investments
      PluggyAccount::Processor.new(@container).send(:process_investments)
      Balance::Materializer.new(@account.reload, strategy: :reverse).materialize_balances
    end

    def hand_kept_balances
      @account.balances.where(currency: "BRL", date: Date.new(2026, 5, 21)..Date.new(2026, 9, 13)).pluck(:balance).map(&:to_i).uniq
    end

    def trade_ids
      @account.entries.where(entryable_type: "Trade").order(:date).pluck(:external_id)
    end

    def history_payload(start: "2026-09-15")
      @pluggy_item.update!(sync_start_date: start)
      @container.update!(activities_fetch_pending: true, raw_holdings_payload: [
        { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "status" => "ACTIVE",
          "quantity" => 500, "value" => 1.2, "balance" => 600, "amount" => 600, "amountOriginal" => 500, "purchaseDate" => "2026-01-14T03:00:00.000Z" }
      ], raw_activities_payload: [
        movement("buy-old", "BUY", date: "2026-01-14", quantity: 1000, value: 1.0, amount: 1000, net: 1000),
        movement("sell-old", "SELL", date: "2026-05-01", quantity: 400, value: 1.05, amount: 420, net: 420),
        movement("sell-new", "SELL", date: "2026-11-01", quantity: 100, value: 1.15, amount: 115, net: 115)
      ])
    end

    # The movements become trades, and the router books the cash they moved.
    def process
      activities = PluggyAccount::Investments::ActivitiesProcessor.new(@container)
      counts = activities.process
      PluggyAccount::Investments::CashRouter.new(@container, activities.movements).route
      counts
    end

    def bought_without_history
      @container.update!(activities_fetch_pending: true, raw_activities_payload: [], raw_holdings_payload: [
        { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "status" => "ACTIVE",
          "quantity" => 5000, "value" => 11, "balance" => 55000, "amountOriginal" => 50000, "purchaseDate" => "2025-11-03T03:00:00.000Z" }
      ])
    end

    # inv-cdb (emptied) matures on 2026-07-22 and pays 1080 out; inv-new is
    # bought for the same 1080 that day.
    def reapplication_payload(extra_buy: false)
      @container.update!(raw_holdings_payload: [
        { "id" => "inv-cdb", "name" => "CDB Banco", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "quantity" => 0, "balance" => 0, "status" => "TOTAL_WITHDRAWAL" },
        { "id" => "inv-new", "name" => "CDB Banco 2", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "quantity" => 1080, "balance" => 1085, "status" => "ACTIVE" },
        { "id" => "inv-twin", "name" => "CDB Banco 3", "type" => "FIXED_INCOME", "subtype" => "CDB", "currencyCode" => "BRL", "quantity" => 1080, "balance" => 1085, "status" => "ACTIVE" }
      ])
      rows = [
        movement("sell-old", "SELL", date: "2026-07-22", quantity: 1000, value: 1.1, amount: 1100, net: 1080),
        movement("buy-new", "BUY", date: "2026-07-22", quantity: 1080, value: 1.0, amount: 1080, net: 1080).merge("investmentId" => "inv-new")
      ]
      rows << movement("buy-twin", "BUY", date: "2026-07-22", quantity: 1080, value: 1.0, amount: 1080.01, net: 1080.01).merge("investmentId" => "inv-twin") if extra_buy
      @container.update!(raw_activities_payload: rows)
    end

    def movement(id, type, date:, amount:, net:, quantity: nil, value: nil, expenses: nil)
      { "id" => id, "investmentId" => "inv-cdb", "type" => type, "date" => "#{date}T00:00:00.000Z", "tradeDate" => "#{date}T00:00:00.000Z",
        "quantity" => quantity, "value" => value, "amount" => amount, "netAmount" => net, "expenses" => expenses }
    end

    def trade_entry(external_id)
      @account.entries.find_by!(external_id: external_id, source: "pluggy", entryable_type: "Trade")
    end

    def cash_entries
      @account.entries.where(entryable_type: "Transaction").order(:date, :external_id).to_a
    end
end
