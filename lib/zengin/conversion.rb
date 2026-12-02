# frozen_string_literal: true

require_relative "../conversion"

module ZenginConverter
  # Pure domain mapping: (Record, Account, params) -> Transfer.
  # Every output field has one method named after it. No file I/O, no encoding, no validation.
  class ZenginConversion
    YEN = /\A(?:\d+|\d{1,3}(?:,\d{3})+)\z/
    ON_HOLD_FILTER = "On-hold payment not transferred"

    FEE_TABLE = [
      { same_bank: true, under_30000: true, fee: 110 },
      { same_bank: true, under_30000: false, fee: 330 },
      { same_bank: false, under_30000: true, fee: 440 },
      { same_bank: false, under_30000: false, fee: 660 }
    ].freeze

    def initialize(params:)
      @params = params
    end

    def on_hold?(payment)
      payment["状態"].to_s == "保留"
    end

    def convert(payment, account)
      Transfer.new(
        reader: payment.reader,
        line: payment.line,
        zengin: {
          "銀行コード" => zengin_bank_code(account),
          "支店コード" => zengin_branch_code(account),
          "預金種目" => zengin_account_type(account),
          "口座番号" => zengin_account_number(account),
          "受取人名カナ" => zengin_payee_kana(account),
          "振込金額" => zengin_transfer_amount(payment, account),
          "顧客コード" => zengin_customer_code(payment)
        }.freeze,
        journal: {
          "日付" => journal_date,
          "取引先コード" => journal_torikisaki_code(payment),
          "取引先名" => journal_torikisaki_name(account),
          "支払金額" => journal_payment_amount(payment),
          "振込手数料" => journal_transfer_fee(payment, account),
          "振込金額" => journal_transfer_amount(payment, account),
          "摘要" => journal_memo(payment)
        }.freeze
      )
    end

    def zengin_bank_code(account)
      account["銀行コード"]
    end

    def zengin_branch_code(account)
      account["支店コード"]
    end

    def zengin_account_type(account)
      account["預金種目"]
    end

    def zengin_account_number(account)
      account["口座番号"]
    end

    def zengin_payee_kana(account)
      account["受取人名カナ"].to_s
    end

    def zengin_transfer_amount(payment, account)
      payment_amount(payment) - transfer_fee(payment, account)
    end

    def zengin_customer_code(payment)
      payment["取引先コード"].to_s
    end

    def journal_date
      @params.fetch("transfer_date")
    end

    def journal_torikisaki_code(payment)
      payment["取引先コード"].to_s
    end

    def journal_torikisaki_name(account)
      account["取引先名"].to_s
    end

    def journal_payment_amount(payment)
      payment_amount(payment)
    end

    def journal_transfer_fee(payment, account)
      transfer_fee(payment, account)
    end

    def journal_transfer_amount(payment, account)
      zengin_transfer_amount(payment, account)
    end

    def journal_memo(payment)
      payment["摘要"].to_s
    end

    def payment_amount(payment)
      Integer(payment["支払金額"].to_s.delete(","), 10)
    end

    def transfer_fee(payment, account)
      return 0 unless account["手数料負担"] == "先方"

      same_bank = account["銀行コード"] == @params.fetch("bank_code")
      under_30000 = payment_amount(payment) < 30_000
      hits = FEE_TABLE.select { |row| row[:same_bank] == same_bank && row[:under_30000] == under_30000 }
      raise "振込手数料表 matched #{hits.size} rows" unless hits.size == 1

      hits.first[:fee]
    end
  end

  # Job-specific output row.
  Transfer = Data.define(:reader, :line, :zengin, :journal) do
    def customer_code
      zengin["顧客コード"]
    end

    def file_name
      reader.file_name
    end

    def issue(rule, field: "", value: "")
      Conversion::Issue.new(rule: rule, reader: reader, row: line, field: field, value: value)
    end
  end
end
