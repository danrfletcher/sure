# frozen_string_literal: true

require "test_helper"

class GocardlessItem::ImporterTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = @family.gocardless_items.create!(
      name: "Monzo", secret_id: "id", secret_key: "key",
      requisition_id: "req-1", institution_id: "MONZO_MONZGB2L"
    )
    @provider = mock("provider")
    @sure_account = @family.accounts.create!(
      name: "Monzo", balance: 0, currency: "GBP", accountable: Depository.new
    )
  end

  def booked(id, amount, date: "2026-11-10", creditor: nil, debtor: nil)
    {
      transactionId: id, bookingDate: date,
      transactionAmount: { amount: amount, currency: "GBP" },
      creditorName: creditor, debtorName: debtor,
      remittanceInformationUnstructured: "ref #{id}"
    }.compact
  end

  def stub_linked_requisition(account_ids = [ "acc-1" ])
    @provider.stubs(:requisition).with("req-1").returns(status: "LN", accounts: account_ids)
    @provider.stubs(:account_details).returns(account: { name: "Current", currency: "GBP", cashAccountType: "CACC" })
    @provider.stubs(:account_balances).returns(balances: [ { balanceType: "interimAvailable", balanceAmount: { amount: "12.50", currency: "GBP" } } ])
  end

  def import!
    GocardlessItem::Importer.new(@item, gocardless_provider: @provider).import
  end

  test "creates accounts from the requisition and keeps the bank's name" do
    stub_linked_requisition
    import!

    account = @item.gocardless_accounts.find_by!(gocardless_account_id: "acc-1")
    assert_equal "Current", account.name
    assert_equal "GBP", account.currency
    assert_equal BigDecimal("12.50"), account.current_balance
  end

  test "imports booked transactions, flips the sign and is idempotent" do
    stub_linked_requisition
    import!
    account = @item.gocardless_accounts.first
    account.ensure_account_provider!(@sure_account)

    @provider.stubs(:account_transactions).returns(
      transactions: {
        booked: [ booked("t1", "-4.20", creditor: "Pret"), booked("t2", "100.00", debtor: "Employer") ],
        pending: [ booked("p1", "-1.00") ]
      }
    )

    2.times do
      account.update_columns(last_pulled_at: nil)
      import!
      GocardlessAccount::Processor.new(account.reload).process
    end

    entries = @sure_account.entries.where(entryable_type: "Transaction").order(:name)
    assert_equal 2, entries.count, "pending skipped, re-import adds no duplicates"
    pret = entries.find_by!(name: "Pret")
    assert_equal BigDecimal("4.20"), pret.amount, "money out is positive in Sure"
    assert_equal BigDecimal("-100.00"), entries.find_by!(name: "Employer").amount
  end

  test "an account pulled within six hours is not pulled again" do
    stub_linked_requisition
    import!
    account = @item.gocardless_accounts.first
    account.ensure_account_provider!(@sure_account)
    account.update_columns(last_pulled_at: 1.hour.ago)

    @provider.expects(:account_transactions).never
    import!
  end

  test "a first pull asks for the full history window, later pulls overlap by a week" do
    stub_linked_requisition
    import!
    account = @item.gocardless_accounts.first
    account.ensure_account_provider!(@sure_account)

    @provider.expects(:account_transactions).with("acc-1", date_from: 730.days.ago.to_date, date_to: Date.current).returns(transactions: { booked: [] })
    import!

    last = 8.hours.ago
    account.reload.update_columns(last_pulled_at: last)
    @provider.expects(:account_transactions).with("acc-1", date_from: (last - 7.days).to_date, date_to: Date.current).returns(transactions: { booked: [] })
    import!
  end

  test "a deactivated account is skipped and the bank stays linked" do
    stub_linked_requisition([ "acc-1", "acc-gone" ])
    @provider.stubs(:account_details).with("acc-gone").raises(Provider::Gocardless::AccountInactiveError.new("gone", :account_inactive))
    @provider.stubs(:account_details).with("acc-1").returns(account: { name: "Current", currency: "GBP", cashAccountType: "CACC" })

    assert_nothing_raised { import! }

    assert @item.reload.good?
    assert_equal [ "acc-1" ], @item.gocardless_accounts.pluck(:gocardless_account_id)
  end

  test "an account the bank refuses is skipped and the others still import" do
    stub_linked_requisition([ "acc-1", "acc-pot" ])
    import!
    main = @item.gocardless_accounts.find_by!(gocardless_account_id: "acc-1")
    pot = @item.gocardless_accounts.find_by!(gocardless_account_id: "acc-pot")
    main.ensure_account_provider!(@sure_account)
    pot.ensure_account_provider!(@family.accounts.create!(name: "Pot", balance: 0, currency: "GBP", accountable: Depository.new))

    refused = Provider::Gocardless::AccountUnavailableError.new("refused", :account_unavailable)
    @provider.stubs(:account_balances).with("acc-pot").raises(refused)
    @provider.stubs(:account_transactions).with("acc-pot", anything).raises(refused)
    @provider.stubs(:account_transactions).with("acc-1", anything).returns(transactions: { booked: [ booked("t1", "-2.00") ] })

    assert_nothing_raised { import! }
    assert @item.reload.good?
    assert_equal 1, main.reload.raw_transactions_payload.size
  end

  test "a pot that answers with the current account's data is ignored" do
    stub_linked_requisition([ "acc-1", "acc-pot" ])
    @provider.stubs(:account_details).with("acc-1").returns(account: { name: "Current", currency: "GBP", cashAccountType: "CACC" })
    @provider.stubs(:account_details).with("acc-pot").returns(account: { name: "Savings", currency: "GBP", cashAccountType: "SVGS" })
    import!
    main = @item.gocardless_accounts.find_by!(gocardless_account_id: "acc-1")
    pot = @item.gocardless_accounts.find_by!(gocardless_account_id: "acc-pot")
    main.ensure_account_provider!(@sure_account)
    pot.ensure_account_provider!(@family.accounts.create!(name: "Pot", balance: 0, currency: "GBP", accountable: Depository.new))
    pot.update_columns(current_balance: BigDecimal("0.04"))

    same = { transactions: { booked: [ booked("t1", "-13.40", creditor: "Hosting Co"), booked("t2", "30.00", debtor: "Acme Ltd") ] } }
    @provider.stubs(:account_balances).returns(balances: [ { balanceType: "interimAvailable", balanceAmount: { amount: "-6.90", currency: "GBP" } } ])
    @provider.stubs(:account_transactions).returns(same)

    import!

    assert_equal 2, main.reload.raw_transactions_payload.size
    assert_equal BigDecimal("-6.90"), main.current_balance
    assert_empty Array(pot.reload.raw_transactions_payload), "the copy is not stored on the pot"
    assert_equal BigDecimal("0.04"), pot.current_balance, "the pot keeps its own balance"
    assert pot.last_pulled_at.present?, "the ignored pull still counts against the bank's allowance"
  end

  test "accounts that share some transaction ids but not their balance are both kept" do
    stub_linked_requisition([ "acc-1", "acc-eur" ])
    @provider.stubs(:account_details).with("acc-1").returns(account: { name: "Main", currency: "GBP", cashAccountType: "CACC" })
    @provider.stubs(:account_details).with("acc-eur").returns(account: { name: "Main", currency: "GBP", cashAccountType: "CACC" })
    import!
    gbp = @item.gocardless_accounts.find_by!(gocardless_account_id: "acc-1")
    eur = @item.gocardless_accounts.find_by!(gocardless_account_id: "acc-eur")
    gbp.ensure_account_provider!(@sure_account)
    eur.ensure_account_provider!(@family.accounts.create!(name: "EUR", balance: 0, currency: "GBP", accountable: Depository.new))

    exchange = { transactions: { booked: [ booked("fx1", "-10.00") ] } }
    @provider.stubs(:account_transactions).returns(exchange)
    @provider.stubs(:account_balances).with("acc-1").returns(balances: [ { balanceType: "interimAvailable", balanceAmount: { amount: "8.50", currency: "GBP" } } ])
    @provider.stubs(:account_balances).with("acc-eur").returns(balances: [ { balanceType: "interimAvailable", balanceAmount: { amount: "3.00", currency: "GBP" } } ])

    import!

    assert_equal 1, gbp.reload.raw_transactions_payload.size
    assert_equal 1, eur.reload.raw_transactions_payload.size
  end

  test "an expired consent marks the item for re-linking and stops" do
    @provider.stubs(:requisition).returns(status: "EX", accounts: [])

    assert_raises(Provider::Gocardless::ConsentExpiredError) { import! }
    assert @item.reload.requires_update?
  end

  test "writes raw responses to the backup directory when configured" do
    Dir.mktmpdir do |dir|
      ENV["GOCARDLESS_RAW_DIR"] = dir
      stub_linked_requisition
      import!
      account = @item.gocardless_accounts.first
      account.ensure_account_provider!(@sure_account)
      @provider.stubs(:account_transactions).returns(transactions: { booked: [ booked("t1", "-1.00") ] })
      import!

      path = File.join(dir, "req-1", "acc-1.transactions.json")
      assert File.exist?(path)
      assert_equal "600", format("%o", File.stat(path).mode & 0o777)
    ensure
      ENV.delete("GOCARDLESS_RAW_DIR")
    end
  end

  test "accounts that share a name are told apart by currency" do
    @provider.stubs(:requisition).returns(status: "LN", accounts: [ "a1", "a2" ])
    @provider.stubs(:account_details).with("a1").returns(account: { name: "Daniel Fletcher", currency: "GBP" })
    @provider.stubs(:account_details).with("a2").returns(account: { name: "Daniel Fletcher", currency: "EUR" })
    @provider.stubs(:account_balances).returns(balances: [])
    import!

    assert_equal [ "Daniel Fletcher (EUR)", "Daniel Fletcher (GBP)" ], @item.gocardless_accounts.pluck(:name).sort
  end
end
