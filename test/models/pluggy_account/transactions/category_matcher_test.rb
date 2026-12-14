require "test_helper"

class PluggyAccount::Transactions::CategoryMatcherTest < ActiveSupport::TestCase
  # Every id of Pluggy's GET /categories (130 categories, read 2026-12-09).
  # Pinned so a change to Pluggy's tree breaks a test instead of quietly
  # leaving transactions uncategorised.
  PLUGGY_CATEGORY_IDS = %w[
      01000000 01010000 01020000 01030000 01040000 01050000 02000000 02010000 02020000 02030000 02030001
      02030002 02030003 02040000 03000000 03010000 03020000 03030000 03040000 03050000 03060000 03070000
      04000000 04010000 04020000 04030000 05000000 05010000 05020000 05030000 05040000 05050000 05060000
      05070000 05080000 05090000 05090001 05090002 05090003 05090004 05090005 05100000 06000000 06010000
      06020000 07000000 07010000 07010001 07010002 07010003 07020000 07020001 07020002 07020003 07020004
      07030000 07030001 07030002 07030003 07040000 07040001 07040002 07040003 08000000 08010000 08020000
      08030000 08040000 08050000 08060000 08070000 08080000 08090000 09000000 09010000 09020000 09030000
      10000000 11000000 11010000 11020000 12000000 12010000 12020000 12030000 12040000 13000000 14000000
      14010000 14020000 15000000 15010000 15020000 15030000 16000000 16010000 16020000 16030000 17000000
      17010000 17020000 17020001 17020002 17020003 17030000 17040000 18000000 18010000 18020000 18030000
      18040000 19000000 19010000 19020000 19030000 19040000 19050000 19050001 19050002 19050003 19050004
      19050005 19050006 20000000 200100000 200200000 200300000 200400000 21000000 99999999
  ].freeze

  setup do
    @family = families(:empty)
    @family.categories.bootstrap!
    @matcher = PluggyAccount::Transactions::CategoryMatcher.new(@family.categories.to_a)
  end

  test "maps Pluggy's categories to Sure's defaults by their most specific prefix" do
    expectations = {
      "01010000" => "Income",
      "02010000" => "Fees",
      "02030002" => "Loan Payments",
      "02030001" => "Mortgage / Rent",
      "07010001" => "Utilities",
      "07030001" => "Sports & Fitness",
      "07030003" => "Personal Care",
      "07040003" => "Entertainment",
      "08020000" => "Shopping",
      "09020000" => "Subscriptions",
      "09010000" => "Entertainment",
      "10000000" => "Groceries",
      "11010000" => "Food & Drink",
      "12020000" => "Travel",
      "13000000" => "Gifts & Donations",
      "15030000" => "Taxes",
      "16020000" => "Fees",
      "17010000" => "Mortgage / Rent",
      "17020002" => "Utilities",
      "17030000" => "Home Improvement",
      "17040000" => "Taxes",
      "18020000" => "Healthcare",
      "19050001" => "Transportation",
      "200300000" => "Insurance",
      "21000000" => "Entertainment"
    }

    expectations.each do |code, expected|
      assert_equal expected, @matcher.match(code)&.name, "#{code} mapped to the wrong category"
    end
  end

  test "leaves money movement, legal obligations, gambling, cashback, bare services and 'other' uncategorised" do
    unmapped = PLUGGY_CATEGORY_IDS.select { |id| id.start_with?("03", "04", "05", "06", "14", "99") } + %w[02000000 07000000 08090000]
    unmapped.each { |code| assert_nil @matcher.match(code), "#{code} should stay uncategorised" }
  end

  test "every code the taxonomy lists is one Pluggy sends" do
    listed = PluggyAccount::Transactions::CategoryTaxonomy::CATEGORY_GROUPS.keys + PluggyAccount::Transactions::CategoryTaxonomy::UNMAPPED
    listed.each do |prefix|
      assert PLUGGY_CATEGORY_IDS.any? { |id| id.start_with?(prefix) }, "#{prefix} matches no Pluggy category"
    end
  end

  test "groups Sure has no default for match only a category the family made" do
    assert_nil @matcher.match("07020002"), "no default education category"

    education = @family.categories.create!(name: "Educação", color: "#000000")
    matcher = PluggyAccount::Transactions::CategoryMatcher.new(@family.categories.reload.to_a)
    assert_equal education, matcher.match("07020002")
  end

  test "matches the default names a Brazilian family sees and its own Portuguese names" do
    supermercado = Struct.new(:id, :name).new(1, "Supermercado")
    saude = Struct.new(:id, :name).new(2, "Saúde")
    matcher = PluggyAccount::Transactions::CategoryMatcher.new([ supermercado, saude ], locale: "pt-BR")

    assert_equal supermercado, matcher.match("10000000")
    assert_equal saude, matcher.match("18040000")
  end

  test "returns nil for unknown, blank or malformed codes" do
    [ nil, "", "abc", "1234", "00000000" ].each { |code| assert_nil @matcher.match(code), code.inspect }
  end
end
