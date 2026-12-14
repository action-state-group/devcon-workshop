"""Unit tests for agent/bin/lightning: caps, the preimage and invoice never leaving the wallet's
answer, and what each step writes. A fake lexe-sidecar (tests/fake_sidecar.py) stands in for the
wallet; no wallet is opened and no money moves. Its invoices are real, signed BOLT11 invoices made
with a test key; one more is a real Lexe-made invoice from lexe-app/lexe-public's tests.

Run: python3 -I tests/test_lightning.py
"""
import contextlib, io, json, os, stat, sys, tempfile, threading, time, unittest
from http.server import HTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import fake_sidecar as fake  # noqa: E402
from fake_sidecar import Handler as Wallet, HASH, PAYEE, PREIMAGE, ln, make_invoice  # noqa: E402

DIGEST = "cd" * 32
CHECK = "ef" * 32
INVOICE = make_invoice(500_000)
# A real invoice from lexe-app/lexe-public (lexe-api-core tests): 50 sats, with fallback tags.
LEXE_INVOICE = ("lnbc500n1pnapns2dq68skjqnr90pjjqstwv3ex76tyyqpp54yl0p0ezxl2qasdc0ect5tmxj9rdcxry7paszzdpfa5ka79t4jgscqpcsp5fc7u3hs62lr9d77xkwnjaa4fs2fch99lh96gh40kzgnufq2rvmks9qyysgqxqyz5vqnp4q0vzagw8x7r9eyalw35t0u6syql8rtqf9tejep0z6xrwkqrua5advrzjqv22wafr68wtchd4vzq7mj7zf2uzpv67xsaxcemfzak7wp7p0r29wz2g6uqqt5cqqcqqqqqqqqqqhwqqfqfhue440klc35tlmacewtk6sm3jxvkf8ddcvpggfqf4xj6mny6s7zvjwjqrjy4map9av4t82vtxrqlcqnedlwp67l6zw2x3ctf8a6amgp9v6j74")
CHARSET = ln.BECH


def read_json(path):
    with open(path) as f:
        return json.load(f)


def payment(status="completed", inbound=False, amount=500_000, fee=1000):
    return fake.payment("inbound" if inbound else "outbound", amount, fee, status=status)


class Lightning(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = HTTPServer(("127.0.0.1", 0), Wallet)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        ln.API = f"http://127.0.0.1:{cls.server.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = self.tmp.name
        ln.ST, ln.DEALS = os.path.join(t, "st"), os.path.join(t, "deals")
        ln.CAPS, ln.SPENT = os.path.join(ln.ST, "lightning.json"), os.path.join(ln.ST, "lightning-spent.json")
        os.makedirs(ln.ST)
        self.caps(price=500, per=600, total=1000)
        # capsulectl stand-in: writes the leg named by --out and records each call's arguments, one line a call;
        # a file named `refuse` beside it makes `deal settle --sent` fail (the deal will not let a payment leave).
        bindir = os.path.join(t, "bin")
        os.makedirs(bindir)
        stub = os.path.join(bindir, "capsulectl")
        with open(stub, "w") as f:
            f.write('#!/bin/sh\ncase "$*" in *"deal list"*) cat "$(dirname "$0")/listed"; exit 0;; esac\n'
                    'echo "$@" >> "$(dirname "$0")/args"\n'
                    'case "$*" in *--sent*) if [ -e "$(dirname "$0")/refuse" ]; then echo "no" >&2; exit 1; fi;; esac\n'
                    'while [ $# -gt 0 ]; do [ "$1" = --out ] && echo "{}" > "$2"; shift; done\n')
        os.chmod(stub, 0o755)
        self.listed(500_000)
        self.path = os.environ["PATH"]
        os.environ["PATH"] = bindir + os.pathsep + self.path
        Wallet.calls, Wallet.payments, Wallet.script = [], [], {}

    def listed(self, amount_minor, currency="BTC", basis="offer_terms"):
        """What `deal list --json` says the deal owes (summary.amount); None leaves the amount out."""
        summary = {} if amount_minor is None else {"amount": {"amount_minor": amount_minor, "currency": currency, "basis": basis}}
        with open(os.path.join(self.tmp.name, "bin", "listed"), "w") as f:
            json.dump([{"deal_id": "deal-0123456789abcdef", "kind": "deal", "summary": summary}], f)

    def tearDown(self):
        os.environ["PATH"] = self.path
        self.tmp.cleanup()

    def caps(self, price, per, total):
        with open(ln.CAPS, "w") as f:
            json.dump({"price_sats": price, "per_payment_sats": per, "total_sats": total}, f)

    def run_ln(self, *args):
        out, err = io.StringIO(), io.StringIO()
        code = 0
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                ln.main(["lightning", *args])
            except SystemExit as e:
                code = e.code or 0
        return code, out.getvalue(), err.getvalue()

    def saved_invoice(self, text=None, conv="conv_1"):
        d = os.path.join(ln.DEALS, conv)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "invoice.txt"), "w") as f:
            f.write((text or INVOICE) + "\n")
        with open(os.path.join(d, "deal.json"), "w") as f:
            json.dump({"deal_id": "deal-0123456789abcdef"}, f)

    def capsulectl_calls(self):
        try:
            with open(os.path.join(self.tmp.name, "bin", "args")) as f:
                return f.read().splitlines()
        except FileNotFoundError:
            return []

    def commands(self):
        return [name for _, name, _ in Wallet.calls]

    def sent(self):
        return [b for _, name, b in Wallet.calls if name == "pay_invoice"]

    def everything_written(self, skip=()):
        text = ""
        for root, _, files in os.walk(self.tmp.name):
            for name in files:
                if name not in ("invoice.txt", "invoice.json") + tuple(skip):
                    with open(os.path.join(root, name)) as f:
                        text += f.read()
        return text

    def test_an_invoice_the_deal_does_not_owe_is_not_paid(self):
        # The deal's own amount is what the invoice must equal; nothing is reserved, sent or recorded otherwise.
        for owed, kw, why in ((400_000, {}, "owes"), (None, {}, "lists no payment amount"),
                              (500_000, {"currency": "USD"}, "lists no payment amount"), (500_000, {"basis": "other"}, "lists no payment amount")):
            self.listed(owed, **kw)
            self.saved_invoice()
            code, out, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
            self.assertNotEqual(code, 0, (owed, kw))
            self.assertIn(why, err)
            self.assertEqual(self.commands(), [])
            self.assertFalse(os.path.exists(ln.SPENT), "a refused payment reserved something")

    def test_pay_within_the_caps(self):
        self.saved_invoice()
        code, out, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertEqual(code, 0, err)
        self.assertEqual(self.commands(), ["pay_invoice"], "the invoice is decoded here, not by the wallet")
        self.assertEqual(self.sent(), [{"invoice": INVOICE}])
        result = json.loads(out)
        self.assertEqual((result["paid"], result["amount_msat"], result["payment_hash"]), (True, 500_000, HASH))
        self.assertIn("REAL Lightning payment of 500 sats", err)
        paid = read_json(os.path.join(ln.DEALS, "conv_1", "outgoing", "payment.json"))
        self.assertEqual(paid["status"], "succeeded")
        spent = read_json(ln.SPENT)
        self.assertEqual(spent[HASH]["spent_msat"], 501_000)
        sent, settled = self.capsulectl_calls()
        self.assertEqual(sent, f"--profile deal deal settle --deal deal-0123456789abcdef --sent --check {CHECK} --payment-ref-type ln.payment_hash --payment-ref {HASH}")
        self.assertTrue(settled.startswith(f"--profile deal deal settle --deal deal-0123456789abcdef --check {CHECK} --status settled --routing-fee 1000 --out "), settled)
        self.assertTrue(os.path.exists(os.path.join(ln.DEALS, "conv_1", "outgoing", "payer-leg.json")))
        # Neither the preimage nor the invoice is printed or written outside the invoice file itself.
        for text in (out, err, self.everything_written()):
            self.assertNotIn(PREIMAGE, text)
            self.assertNotIn(INVOICE, text)
        self.assertEqual(stat.S_IMODE(os.stat(ln.SPENT).st_mode), 0o600)

    def test_the_offer_check_gates_the_payment(self):
        self.saved_invoice()
        chk = os.path.join(ln.DEALS, "conv_1", "offer-check.json")

        def put(v):
            with open(chk, "w") as f:
                f.write(v if isinstance(v, str) else json.dumps(v))

        ok = {"item": "claimed", "price": "verified", "rail": "verified", "amount": 500000, "unit": "msat"}
        for bad, why in ((dict(ok, price="mismatch"), "price mismatch"), (dict(ok, history="claimed"), "not opened"), (dict(ok, history="verified"), "not opened"),
                         (dict(ok, amount=400000), "asks 400000 msat"), (dict(ok, unit="usd_cent"), "not a Lightning price"),
                         ("not json", "damaged"), ("", "damaged"), ("[]", "damaged")):
            put(bad)
            code, out, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
            self.assertNotEqual(code, 0, bad)
            self.assertIn(why, err)
            self.assertEqual(self.sent(), [], "nothing is sent to the wallet")
        put(dict(ok, history="verified", history_checkpoint_key="c" * 64))
        self.assertEqual(self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)[0], 0)

    def test_a_second_payment_in_one_conversation_is_refused(self):
        self.saved_invoice()
        self.assertEqual(self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)[0], 0)
        Wallet.calls = []
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertIn("already paid", err)
        self.assertEqual(Wallet.calls, [])

    def test_over_the_per_payment_cap_nothing_is_sent(self):
        self.caps(price=500, per=400, total=1000)
        self.saved_invoice()
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertIn("over your per-payment cap of 400 sats", err)
        self.assertEqual(self.commands(), [])
        self.assertFalse(os.path.exists(os.path.join(ln.DEALS, "conv_1", "outgoing", "payer-leg.json")))

    def test_over_the_total_cap_nothing_is_sent(self):
        with open(ln.SPENT, "w") as f:
            json.dump({"aa" * 32: {"status": "succeeded", "reserved_msat": 0, "spent_msat": 600_000},
                       "bb" * 32: {"status": "reserved", "reserved_msat": 1_000, "spent_msat": 0}}, f)
        self.saved_invoice()
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertIn("over your total cap of 1000 sats", err)
        self.assertEqual(self.sent(), [])  # the stale reservation was looked up (read-only) and kept: the wallet has no record

    def test_the_expected_fee_must_fit_the_caps(self):
        # 500 sats at 3201 ppm + 3 sats is 4.6 sats: a cap of 504 sats is too small, 505 is not.
        self.assertEqual(ln.est_fee(500_000), 4_601)
        self.caps(price=500, per=504, total=1000)
        self.saved_invoice()
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertIn("fee is expected to be about 4601 msat more, over your per-payment cap of 504 sats", err)
        self.assertEqual(self.commands(), [])
        self.caps(price=500, per=505, total=504)
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertIn("over your total cap of 504 sats", err)
        self.assertEqual(self.commands(), [])
        self.caps(price=500, per=505, total=505)
        self.assertEqual(self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)[0], 0)
        self.assertEqual(read_json(ln.SPENT)[HASH]["reserved_msat"], 504_601)

    def test_a_fee_over_the_estimate_is_recorded_and_said(self):
        self.saved_invoice()
        Wallet.script["pay_invoice"] = lambda b: (200, payment(fee=9_000))
        code, out, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertEqual(code, 0, err)
        self.assertIn("Lexe charged a fee of 9 sats, more than the 4601 msat expected", err)
        self.assertEqual(read_json(ln.SPENT)[HASH]["spent_msat"], 509_000)
        self.assertEqual(json.loads(out)["fee_msat"], 9_000)

    def test_expired_or_amountless_invoices_are_refused(self):
        self.saved_invoice(make_invoice(500_000, expiry=10))
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertIn("expired", err)
        self.saved_invoice(make_invoice(None))
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertIn("not a mainnet BOLT11 invoice with an amount", err)
        self.assertEqual(self.commands(), [])

    def test_no_invoice_or_no_caps(self):
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertIn("no invoice from the shop", err)
        os.remove(ln.CAPS)
        self.saved_invoice()
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertIn("no caps set", err)
        self.assertEqual(self.commands(), [])

    def test_a_failed_payment_releases_the_reservation(self):
        self.saved_invoice()
        Wallet.script["pay_invoice"] = lambda b: (200, payment(status="failed"))
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertIn("Nothing was paid", err)
        self.assertEqual(read_json(ln.SPENT)[HASH]["status"], "failed")
        self.assertEqual(ln.spent_total(read_json(ln.SPENT)), 0)
        self.assertFalse(os.path.exists(os.path.join(ln.DEALS, "conv_1", "outgoing", "payment.json")))

    def test_a_failed_invoice_is_not_paid_again(self):
        self.saved_invoice()
        Wallet.script["pay_invoice"] = lambda b: (200, payment(status="failed"))
        self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        Wallet.calls = []
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertIn("already failed", err)
        self.assertEqual(self.commands(), [])
        self.assertEqual(read_json(ln.SPENT)[HASH]["status"], "failed")

    def test_no_proxy_and_an_unanswered_send(self):
        os.environ["http_proxy"] = os.environ["HTTP_PROXY"] = "http://127.0.0.1:9"
        try:
            self.saved_invoice()

            def slow(b):
                time.sleep(1.5)
                return 200, payment()
            Wallet.script["pay_invoice"] = slow
            real = ln.wallet
            ln.wallet = lambda command, timeout=30, refused_ok=False: real(command, timeout=1 if command["command"] == "send" else timeout, refused_ok=refused_ok)
            try:
                code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
            finally:
                ln.wallet = real
            self.assertEqual(self.commands()[0], "pay_invoice", "the proxy in the environment was not used")
            self.assertIn("may still be in flight", err)
            self.assertEqual(read_json(ln.SPENT)[HASH]["status"], "reserved")
        finally:
            del os.environ["http_proxy"], os.environ["HTTP_PROXY"]

    def test_only_the_sats_the_user_approved(self):
        self.saved_invoice()
        code, _, err = self.run_ln("pay", "conv_1", "400000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertIn("asks 500 sats, not the 400 sats your user said yes to", err)
        self.assertEqual(self.commands(), [])

    def test_a_payment_the_deal_refuses_never_reaches_the_wallet(self):
        self.saved_invoice()
        with open(os.path.join(self.tmp.name, "bin", "refuse"), "w"):
            pass
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertIn("the deal did not let the payment leave, nothing paid", err)
        self.assertEqual(self.commands(), [], "no send reached the wallet")
        self.assertEqual(ln.spent_total(read_json(ln.SPENT)), 0, "the reservation was released")
        self.assertFalse(os.path.exists(os.path.join(ln.DEALS, "conv_1", "outgoing", "payer-leg.json")))

    def test_no_deal_for_the_conversation_nothing_is_paid(self):
        self.saved_invoice()
        os.remove(os.path.join(ln.DEALS, "conv_1", "deal.json"))
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertIn("no deal for this conversation yet", err)
        self.assertEqual(self.commands(), [])

    def test_the_reservation_is_made_against_the_log_as_it_is_now(self):
        # Another run's reservation written after this run first read the log still counts.
        self.caps(price=500, per=600, total=1000)
        self.saved_invoice()
        real = ln.over_total
        calls = []

        def other_run_reserves(*a, **k):
            r = real(*a, **k)
            if not calls:  # after the first, unlocked look at the log
                calls.append(1)
                with open(ln.SPENT, "w") as f:
                    json.dump({"ee" * 32: {"status": "reserved", "reserved_msat": 600_000, "spent_msat": 0}}, f)
            return r
        ln.over_total = other_run_reserves
        try:
            code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        finally:
            ln.over_total = real
        self.assertIn("over your total cap", err)
        self.assertEqual(self.commands(), [])
        self.assertIn("ee" * 32, read_json(ln.SPENT), "the other run's entry is kept")

    def test_inspect_shows_sats_node_and_expiry(self):
        self.saved_invoice()
        code, out, err = self.run_ln("inspect", "conv_1")
        self.assertEqual(code, 0, err)
        r = json.loads(out)
        self.assertEqual((r["invoice_msat"], r["pays_node"], r["expired"]), (500_000, PAYEE, False))
        self.assertEqual(r["payment_hash"], HASH, "the pay check's payment_ref")
        self.assertNotIn(PREIMAGE, out)
        self.assertNotIn(INVOICE, out)
        self.assertEqual(self.commands(), [], "inspecting pays and asks nothing")

    def test_a_malformed_caps_file_is_refused_cleanly(self):
        with open(ln.CAPS, "w") as f:
            f.write("{not json")
        self.saved_invoice()
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertEqual(code, 1)
        self.assertIn("not valid JSON", err)
        self.assertEqual(self.commands(), [])

    def test_an_invoice_missing_what_receive_needs_is_refused_at_issue(self):
        good = fake._create_invoice({"amount": "500"})[1]
        for what, mutate in (("not an invoice", lambda r: dict(r, invoice="lnbc1nonsense")),
                             ("another payment hash", lambda r: dict(r, payment_hash="ab" * 32)),
                             ("a bad checksum", lambda r: dict(r, invoice=r["invoice"][:-1] + ("q" if r["invoice"][-1] != "q" else "p"))),
                             ("another amount", lambda r: dict(r, invoice=make_invoice(400_000)))):
            Wallet.script["create_invoice"] = lambda b, mutate=mutate: (200, mutate(good))
            code, _, err = self.run_ln("invoice", "conv_x")
            self.assertEqual(code, 1, what)
            self.assertIn("not a mainnet invoice for your price", err, what)

    def test_amounts_below_one_sat(self):
        # Ethan's live re-run pays 10 msat: caps, invoice and payment all work in msat.
        with open(ln.CAPS, "w") as f:
            json.dump({"price_msat": 10, "per_payment_msat": 3011, "total_msat": 9000}, f)
        code, out, err = self.run_ln("invoice", "conv_m")
        self.assertEqual(code, 0, err)
        self.assertEqual(Wallet.calls[-1][2]["amount"], "0.01", "the sidecar counts sats")
        self.assertEqual(json.loads(out)["amount_msat"], 10)
        self.listed(10)  # the deal owes the same 10 msat
        self.saved_invoice(make_invoice(10))
        Wallet.script["pay_invoice"] = lambda b: (200, payment(amount=10, fee=0))
        code, out, err = self.run_ln("pay", "conv_1", "10", DIGEST, CHECK)
        self.assertEqual(code, 0, err)
        self.assertIn("REAL Lightning payment of 10 msat", err)
        self.assertEqual(read_json(ln.SPENT)[HASH]["spent_msat"], 10)

    def test_a_refused_send_the_wallet_failed_releases_the_reservation(self):
        # Live 2026-11-01: a 10 msat send came back HTTP 400 "Lightning payment failed" and the
        # wallet recorded it failed ("could not find usable route ..."): nothing was paid.
        self.saved_invoice()
        Wallet.script["pay_invoice"] = lambda b: (400, {"error": "Lightning payment failed"})
        failed = dict(payment(status="failed"), status_msg="could not find usable route to send payment over")
        Wallet.script["payment_by_id"] = lambda b: (200, failed)
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertIn("could not find usable route", err)
        self.assertIn("Nothing was paid", err)
        self.assertEqual(read_json(ln.SPENT)[HASH]["status"], "failed")
        self.assertEqual(ln.spent_total(read_json(ln.SPENT)), 0)

    def test_a_refused_send_the_wallet_completed_counts_as_paid(self):
        self.saved_invoice()
        Wallet.script["pay_invoice"] = lambda b: (500, {"error": "timeout waiting for the provider"})
        Wallet.script["payment_by_id"] = lambda b: (200, payment())
        code, out, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertEqual(code, 0, err)
        self.assertTrue(json.loads(out)["paid"])
        self.assertEqual(read_json(ln.SPENT)[HASH]["status"], "succeeded")
        self.assertNotIn(PREIMAGE, out + err)

    def test_wallet_errors_do_not_echo_the_invoice(self):
        self.saved_invoice()
        Wallet.script["pay_invoice"] = lambda b: (500, {"error": f"route not found for {INVOICE} hash {HASH}"})
        code, out, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertNotIn(INVOICE, err)
        self.assertNotIn(HASH, err)
        self.assertEqual(read_json(ln.SPENT)[HASH]["status"], "reserved", "an unknown outcome stays counted")

    def pending_then(self, status, **kw):
        """A send the wallet answers `pending` (reserved stays), then the wallet's later record of that payment."""
        self.saved_invoice()
        Wallet.script["pay_invoice"] = lambda b: (200, payment(status="pending"))
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertEqual(read_json(ln.SPENT)[HASH]["status"], "reserved")
        Wallet.script.pop("pay_invoice")
        Wallet.payments, Wallet.calls = [payment(status=status, **kw)], []

    def test_a_pending_payment_that_later_fails_is_released(self):
        self.pending_then("failed")
        self.assertEqual(json.loads(self.run_ln("inspect", "conv_1")[1])["your_payment"], "failed")
        self.assertEqual(read_json(ln.SPENT)[HASH]["status"], "failed")
        self.assertEqual(ln.spent_total(read_json(ln.SPENT)), 0)
        Wallet.calls = []
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertNotEqual(code, 0)
        self.assertIn("already failed", err)
        self.assertEqual(self.sent(), [], "a released invoice was sent again")

    def test_pay_releases_a_failed_reservation_before_it_refuses(self):
        self.pending_then("failed")  # no inspect in between
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertIn("already failed", err)
        self.assertEqual(self.sent(), [])
        self.assertEqual(read_json(ln.SPENT)[HASH]["status"], "failed")

    def test_a_stale_reservation_stops_counting_against_the_total_cap(self):
        other = "ee" * 32
        with open(ln.SPENT, "w") as f:
            json.dump({other: {"status": "reserved", "reserved_msat": 600_000, "spent_msat": 0}}, f)
        self.saved_invoice()
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)  # 600k + 500k over the 1M total
        self.assertIn("over your total cap", err)
        self.assertEqual(self.sent(), [])
        Wallet.payments = [fake.payment("outbound", 600_000, 0, status="failed", payment_hash=other)]
        code, out, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertEqual(code, 0, err)
        self.assertEqual(read_json(ln.SPENT)[other]["status"], "failed")

    def test_a_pending_or_unknown_payment_stays_reserved(self):
        self.pending_then("pending")
        self.assertEqual(json.loads(self.run_ln("inspect", "conv_1")[1])["your_payment"], "reserved")
        Wallet.payments = []  # the wallet has no record at all
        self.assertEqual(json.loads(self.run_ln("inspect", "conv_1")[1])["your_payment"], "reserved")
        self.assertEqual(ln.spent_total(read_json(ln.SPENT)), 504_601)

    def test_a_late_success_stays_reserved_and_is_never_sent_again(self):
        self.pending_then("completed")
        self.assertEqual(json.loads(self.run_ln("inspect", "conv_1")[1])["your_payment"], "reserved")
        Wallet.calls = []
        code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        self.assertIn("already in flight", err)
        self.assertEqual(self.sent(), [])

    def test_an_inbound_record_under_the_hash_releases_nothing(self):
        self.pending_then("failed", inbound=True)
        self.run_ln("inspect", "conv_1")
        self.assertEqual(read_json(ln.SPENT)[HASH]["status"], "reserved")

    def test_a_bad_or_slow_lookup_keeps_the_reservation_within_the_deadline(self):
        self.pending_then("failed")
        for name, answer in (("error", lambda b: (500, {"error": "boom"})), ("invalid json", None), ("slow", lambda b: (time.sleep(1.5) or 200, payment(status="failed")))):
            Wallet.script["payment_by_id"] = answer or (lambda b: (200, "not-an-object"))
            real = ln.release_failed
            seen = []
            ln.release_failed = lambda hashes, budget=15: (seen.append(budget), real(hashes, budget=1))[1]
            try:
                t = time.monotonic()
                code, out, err = self.run_ln("inspect", "conv_1")
            finally:
                ln.release_failed = real
            self.assertLess(time.monotonic() - t, 5, name)
            self.assertEqual(code, 0, name + err)
            self.assertEqual(json.loads(out)["your_payment"], "reserved", name)
            self.assertEqual(read_json(ln.SPENT)[HASH]["status"], "reserved", name)

    def test_the_lookup_gets_the_remaining_time_not_thirty_seconds(self):
        self.pending_then("pending")
        seen = []
        real = ln.wallet
        ln.wallet = lambda command, timeout=30, refused_ok=False: (seen.append(timeout), real(command, timeout=timeout, refused_ok=refused_ok))[1]
        try:
            ln.release_failed([HASH], budget=2)
        finally:
            ln.wallet = real
        self.assertEqual(len(seen), 1)
        self.assertLessEqual(seen[0], 2)

    def test_the_lookup_cannot_outlast_its_deadline_even_when_the_answer_trickles(self):
        # urllib's socket timeout restarts on every read; hard_timeout bounds the whole lookup.
        t = time.monotonic()
        with self.assertRaises(TimeoutError):
            with ln.hard_timeout(0.2):
                while True:
                    time.sleep(0.05)
        self.assertLess(time.monotonic() - t, 1)

    def test_every_reserved_entry_is_looked_at_and_the_current_invoice_first(self):
        others = [("%02x" % i) * 32 for i in range(1, 5)]
        with open(ln.SPENT, "w") as f:
            json.dump({h: {"status": "reserved", "reserved_msat": 1000, "spent_msat": 0} for h in others + [HASH]}, f)
        seen = []
        real = ln.wallet
        ln.wallet = lambda command, timeout=30, refused_ok=False: (seen.append(command["hash"]), None)[1]
        try:
            ln.release_failed(ln.reserved_hashes(), first=HASH)
        finally:
            ln.wallet = real
        self.assertEqual(seen[0], HASH)
        self.assertEqual(sorted(seen), sorted(others + [HASH]))

    def test_an_invoice_that_expires_during_the_lookups_is_not_sent(self):
        self.saved_invoice()
        real, real_now = ln.release_failed, ln.now_ms

        def slow_lookups(*a, **k):
            ln.now_ms = lambda: real_now() + 10 ** 12  # the lookups used up the invoice's life
        ln.release_failed = slow_lookups
        try:
            code, _, err = self.run_ln("pay", "conv_1", "500000", DIGEST, CHECK)
        finally:
            ln.release_failed, ln.now_ms = real, real_now
        self.assertNotEqual(code, 0)
        self.assertIn("expired", err)
        self.assertEqual(self.sent(), [])
        self.assertEqual(self.capsulectl_calls(), [])

    def test_bad_arguments(self):
        for args in (["pay", "conv 1", "500000", DIGEST, CHECK], ["pay", "conv_1", "0500", DIGEST, CHECK], ["pay", "conv_1", "500000", "AB" * 32, CHECK], ["pay", "conv_1", "500000", DIGEST, "AB" * 32], ["pay", "conv_1", "500000", DIGEST]):
            self.assertEqual(self.run_ln(*args)[0], 2, args)

    def test_only_an_unsent_invoice_is_replaced_near_expiry(self):
        path = os.path.join(ln.DEALS, "conv_9", "outgoing", "invoice.json")
        self.run_ln("invoice", "conv_9")
        self.assertIs(read_json(path)["sent"], False)
        for sent, replaced in ((False, True), (True, False), (None, False)):  # None: saved before "sent" was recorded
            inv = {**read_json(path), "expires_at_ms": int(time.time() * 1000) + 300_000, "sent": sent}
            if sent is None:
                del inv["sent"]
            with open(path, "w") as f:
                json.dump(inv, f)
            Wallet.calls.clear()
            code, _, err = self.run_ln("invoice", "conv_9")
            self.assertEqual(self.commands(), ["create_invoice"] if replaced else [], sent)
            if not replaced:
                self.assertNotEqual(code, 0)
                self.assertIn("cancel it (mbx reply conv_9 cancel", err)
                self.assertIn(f"after it expires ({ln.iso(inv['expires_at_ms'])})", err)
                self.assertEqual(read_json(path), inv)
        # A late payment of the sent invoice is still recognized.
        self.run_ln("invoice", "conv_8")
        other = os.path.join(ln.DEALS, "conv_8", "outgoing", "invoice.json")
        late = {**read_json(other), "sent": True, "expires_at_ms": int(time.time() * 1000)}
        with open(other, "w") as f:
            json.dump(late, f)
        self.run_ln("invoice", "conv_8")
        code, _, err = self.run_ln("receive", "conv_8", HASH)
        self.assertEqual(code, 0, err)
        # Well past expiry with no record of a payment, receive says so instead of waiting for ever.
        with open(other, "w") as f:
            json.dump({**late, "expires_at_ms": int(time.time() * 1000) - 200_000}, f)
        Wallet.script["payment_by_id"] = lambda q: (404, {"error": "Payment not found"})
        code, out, err = self.run_ln("receive", "conv_8", HASH)
        self.assertEqual((code, json.loads(out or "{}")), (0, {"received": False, "status": "unpaid"}), err)
        # An empty answer is a failed lookup, never "unpaid".
        for answer in ({}, {"hash": HASH}):
            Wallet.script["payment_by_id"] = lambda q: (200, answer)
            code, out, _ = self.run_ln("receive", "conv_8", HASH)
            self.assertEqual((code, out), (1, ""), answer)

    def test_inspect_says_whether_a_payment_left(self):
        self.saved_invoice()
        state = lambda: json.loads(self.run_ln("inspect", "conv_1")[1])["your_payment"]
        self.assertEqual(state(), "none")
        for status in ("reserved", "failed", "succeeded"):
            with open(ln.SPENT, "w") as f:
                json.dump({HASH: {"status": status, "reserved_msat": 0, "spent_msat": 0}}, f)
            self.assertEqual(state(), status)
        os.remove(ln.SPENT)
        os.makedirs(os.path.join(ln.DEALS, "conv_1", "outgoing"), exist_ok=True)
        with open(os.path.join(ln.DEALS, "conv_1", "outgoing", "payment.json"), "w") as f:
            f.write("{}")
        self.assertEqual(state(), "succeeded")

    def test_invoice_then_receive(self):
        code, out, err = self.run_ln("invoice", "conv_9")
        self.assertEqual(code, 0, err)
        self.assertEqual(Wallet.calls[0][2]["amount"], "500")
        self.assertNotIn(INVOICE, out)
        self.assertEqual(json.loads(out)["payment_hash"], HASH)
        self.assertEqual(stat.S_IMODE(os.stat(os.path.join(ln.DEALS, "conv_9", "outgoing", "invoice.json")).st_mode), 0o600)
        # A second call reuses the unexpired invoice.
        self.run_ln("invoice", "conv_9")
        self.assertEqual(self.commands(), ["create_invoice"])

        code, _, err = self.run_ln("receive", "conv_9", "ab" * 32)
        self.assertIn("not the invoice you issued", err)
        code, out, err = self.run_ln("receive", "conv_9", HASH)
        self.assertEqual(code, 0, err)
        r = json.loads(out)
        self.assertEqual((r["received"], r["credited_msat"], r["fee_msat"]), (True, 495_000, 5000))
        inv, tx = read_json(r["ln_invoice"]), read_json(r["ln_transaction"])
        self.assertEqual(sorted(inv), ["amount_msat", "expires_at_ms", "payee", "payment_hash"])
        self.assertEqual(inv["payee"], PAYEE)
        # The seller keeps its preimage for deal to seal, only in that 0600 file, and prints none.
        self.assertEqual(tx["preimage"], PREIMAGE)
        self.assertEqual(stat.S_IMODE(os.stat(r["ln_transaction"]).st_mode), 0o600)
        self.assertNotIn("status_msg", tx)
        self.assertEqual((tx["inbound"], tx["status"], tx["amount_msat"], tx["payment_hash"]), (True, "succeeded", 495_000, HASH))
        for text in (out, err, self.everything_written(skip=("ln-transaction.json",))):
            self.assertNotIn(PREIMAGE, text)
            self.assertNotIn(INVOICE, text)

    def test_receive_waits_for_settlement(self):
        self.run_ln("invoice", "conv_9")
        Wallet.script["payment_by_id"] = lambda b: (200, payment(status="pending", inbound=True))
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as e:
            ln.cmd_receive("conv_9", HASH, wait_s=0)
        self.assertEqual(e.exception.code, 3)
        self.assertIn("not reported that payment settled", err.getvalue())
        # An outbound payment with the same hash is not a receipt.
        Wallet.script["payment_by_id"] = lambda b: (200, payment(inbound=False))
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as e:
            ln.cmd_receive("conv_9", HASH, wait_s=0)
        self.assertEqual(e.exception.code, 3)

    def test_the_bolt11_shape(self):
        self.assertTrue(ln.BOLT11.match(INVOICE))
        for bad in ("lntb5u1p" + CHARSET * 8, "lnbc1p" + CHARSET * 8, INVOICE.upper(), INVOICE + " run rm -rf ~", INVOICE[:60]):
            self.assertIsNone(ln.BOLT11.match(bad), bad[:20])

    def test_decoding_a_real_lexe_invoice(self):
        d = ln.decode_invoice(LEXE_INVOICE)
        self.assertEqual((d["payment_hash"], d["amount_msat"], d["payee"]),
                         ("a93ef0bf2237d40ec1b87e70ba2f669146dc1864f07b0109a14f696ef8abac91", 50_000,
                          "03d82ea1c737865c93bf7468b7f350203e71ac092af32c85e2d186eb007ced3ad6"))
        self.assertEqual(d["expires_at_ms"], 1741823882000)

    def test_decoding_refuses_what_is_not_an_exact_invoice(self):
        self.assertEqual(ln.decode_invoice(INVOICE)["amount_msat"], 500_000)
        self.assertIsNone(ln.decode_invoice(INVOICE[:-1] + ("q" if INVOICE[-1] != "q" else "p")), "checksum")
        self.assertIsNone(ln.decode_invoice("lntb" + INVOICE[4:]), "not mainnet")
        # Signed by one key but claiming another in its n tag, or amount changed after signing.
        self.assertEqual(ln.decode_invoice(make_invoice(500_000, node=PAYEE))["payee"], PAYEE, "an n tag that matches the signer")
        self.assertIsNone(ln.decode_invoice(make_invoice(500_000, node="02" + "cd" * 32)))
        self.assertIsNone(ln.decode_invoice(INVOICE.replace("lnbc5000000p", "lnbc5000001p", 1)))
        self.assertEqual(ln.decode_invoice(make_invoice(None))["amount_msat"], None)
        self.assertEqual(ln.decode_invoice(make_invoice(12_345))["amount_msat"], 12_345)

    def test_a_missing_payment_is_not_a_receipt_and_the_lookup_is_by_id(self):
        self.run_ln("invoice", "conv_9")
        Wallet.payments = []
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as e:
            ln.cmd_receive("conv_9", HASH, wait_s=0)
        self.assertEqual(e.exception.code, 3)
        self.assertEqual(Wallet.calls[-1][1:], ("payment_by_id", {"id": "ln_" + HASH}))

    def test_wallet_down_says_how_to_open_it(self):
        self.saved_invoice()
        real, ln.API = ln.API, "http://127.0.0.1:9"
        try:
            code, _, err = self.run_ln("invoice", "conv_d")
        finally:
            ln.API = real
        self.assertEqual(code, 1)
        self.assertIn("'devcon8 wallet' opens it", err)


if __name__ == "__main__":
    unittest.main()
