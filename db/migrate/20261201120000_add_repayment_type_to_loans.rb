# frozen_string_literal: true

# How a loan's repayments split principal and interest. The default is
# `annuity` because it IS what the engine already builds -- one level payment --
# so every existing loan keeps its schedule row for row.
#
# A plain string with a check constraint, as for `day_count_convention`: adding
# a repayment type later (interest-only) is a constraint swap, not a type change.
class AddRepaymentTypeToLoans < ActiveRecord::Migration[8.1]
  TYPES = %w[annuity linear].freeze
  CONSTRAINT = "chk_loans_repayment_type"

  def change
    add_column :loans, :repayment_type, :string,
      null: false, default: "annuity"

    add_check_constraint :loans,
      "repayment_type IN (#{TYPES.map { |v| "'#{v}'" }.join(', ')})",
      name: CONSTRAINT
  end
end
