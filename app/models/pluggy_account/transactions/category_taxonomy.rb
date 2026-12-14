# frozen_string_literal: true

# Maps Pluggy's category codes (GET /categories, a transaction's `categoryId`)
# onto the family's existing Sure categories.
#
# A code has 8 digits: two for the group, two for the category, two for the
# subcategory, two for a detail ("07010001" is Services > Telecommunications
# > Internet). The insurance subcategories break the pattern with 9 digits
# ("200100000"), and still begin with their group's two. A code resolves to
# its most specific prefix listed here (8, 6, 4, then 2 digits), so a
# subcategory with no entry of its own takes its parent's.
#
# Left unmapped, so the transaction stays uncategorised for the user's rules
# or the AI categoriser (a wrong category is worse than none):
#
# * 03 Investments, 04 Same person transfer, 05 Transfers (with 0510, credit
#   card payment): money moving between accounts, which the importer already
#   marks (PluggyAccount::Transactions::Processor::FUNDS_MOVEMENT_CATEGORY)
#   and Sure's transfer matching pairs.
# * 06 Legal obligations (blocked balances, alimony), 14 Gambling and
#   99 Other: no honest Sure equivalent.
# * 02 Loans and financing as a group: it covers both what a loan costs and
#   the loan itself, so only its categories are mapped.
# * 0809 Cashback: money back, filed under Shopping by Pluggy.
# * 07000000, the bare Services group: what a bank sends when it has no idea.
#   XP sends it for most Pix, whether the city's property tax or a
#   marketplace checkout, so mapping it put them all under Services.
#   Services' own categories (0701 and on) still map.
#
# Groups Sure has no default for (education, pets, housing) are listed with
# aliases only: they match a category the family made, never a default.
module PluggyAccount::Transactions::CategoryTaxonomy
  # Codes whose prefix would map them but that must stay uncategorised.
  UNMAPPED = %w[07000000 08090000].freeze

  # `key` is the Sure default-category translation key
  # (Category::DEFAULT_CATEGORY_TRANSLATION_KEYS), compared with the default's
  # name in the family's locale; `aliases` match a category the user renamed
  # or made, in English or Portuguese, case- and punctuation-insensitively.
  CATEGORY_GROUPS = {
    "01" => { key: :income, aliases: [ "income", "renda", "receita", "salário" ] },
    "0201" => { key: :fees, aliases: [ "fees", "tarifas", "taxas" ] },
    "0202" => { key: :fees, aliases: [ "fees", "tarifas", "taxas", "juros" ] },
    "0203" => { key: :loan_payments, aliases: [ "loan payments", "pagamento de empréstimos", "empréstimos", "financiamento" ] },
    "02030001" => { key: :mortgage_rent, aliases: [ "mortgage rent", "mortgage", "financiamento aluguel", "financiamento imobiliário" ] },
    "0204" => { key: :loan_payments, aliases: [ "loan payments", "pagamento de empréstimos", "empréstimos" ] },
    "07" => { key: :services, aliases: [ "services", "serviços" ] },
    "0701" => { key: :utilities, aliases: [ "utilities", "contas da casa", "telecomunicações", "internet e celular" ] },
    "0702" => { key: nil, aliases: [ "education", "educação" ] },
    "0703" => { key: :sports_and_fitness, aliases: [ "sports and fitness", "esportes e academia", "academia", "esportes" ] },
    "07030003" => { key: :personal_care, aliases: [ "personal care", "cuidados pessoais", "bem estar" ] },
    "0704" => { key: :entertainment, aliases: [ "entertainment", "lazer", "entretenimento" ] },
    "08" => { key: :shopping, aliases: [ "shopping", "compras" ] },
    "0803" => { key: nil, aliases: [ "pets", "pet", "animais de estimação" ] },
    "09" => { key: :subscriptions, aliases: [ "subscriptions", "assinaturas" ] },
    "0901" => { key: :entertainment, aliases: [ "entertainment", "lazer", "entretenimento", "jogos" ] },
    "10" => { key: :groceries, aliases: [ "groceries", "supermercado", "mercado" ] },
    "11" => { key: :food_and_drink, aliases: [ "food and drink", "alimentação", "restaurantes", "dining", "restaurants" ] },
    "12" => { key: :travel, aliases: [ "travel", "viagens", "viagem" ] },
    "13" => { key: :gifts_and_donations, aliases: [ "gifts and donations", "presentes e doações", "doações" ] },
    "15" => { key: :taxes, aliases: [ "taxes", "impostos" ] },
    "16" => { key: :fees, aliases: [ "fees", "tarifas", "tarifas bancárias", "taxas bancárias" ] },
    "17" => { key: nil, aliases: [ "housing", "moradia", "casa" ] },
    "1701" => { key: :mortgage_rent, aliases: [ "mortgage rent", "rent", "financiamento aluguel", "aluguel" ] },
    "1702" => { key: :utilities, aliases: [ "utilities", "contas da casa", "água luz e gás" ] },
    "1703" => { key: :home_improvement, aliases: [ "home improvement", "reforma e manutenção da casa", "casa" ] },
    "1704" => { key: :taxes, aliases: [ "taxes", "impostos" ] },
    "18" => { key: :healthcare, aliases: [ "healthcare", "health", "saúde" ] },
    "19" => { key: :transportation, aliases: [ "transportation", "transport", "transporte" ] },
    "20" => { key: :insurance, aliases: [ "insurance", "seguros", "seguro" ] },
    "21" => { key: :entertainment, aliases: [ "entertainment", "lazer", "entretenimento" ] }
  }.freeze

  PREFIX_LENGTHS = [ 8, 6, 4, 2 ].freeze

  # The taxonomy group for a Pluggy category code, or nil when the code is
  # unknown or deliberately unmapped.
  def category_group(category_id)
    code = category_id.to_s.strip
    return nil unless code.match?(/\A\d{8,9}\z/)
    return nil if UNMAPPED.include?(code)

    PREFIX_LENGTHS.each do |length|
      group = CATEGORY_GROUPS[code[0, length]]
      return group if group
    end
    nil
  end
end
