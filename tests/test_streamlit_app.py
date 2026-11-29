"""Tests for the core logic and the Streamlit UI. Run from the project folder:
    python -m pytest -q
"""
import os
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
os.chdir(ROOT)  # Streamlit reads .streamlit/secrets.toml relative to the working directory

import telecom_core as core  # noqa: E402
from streamlit.testing.v1 import AppTest  # noqa: E402

APP = str(ROOT / "streamlit_app.py")
PASSWORD = "Admin@12345"


# ---- password hashing -------------------------------------------------------
def test_hash_roundtrip_and_wrong_password():
    stored = core.hash_password("correct horse", iterations=1000)
    assert core.verify_password("correct horse", stored)
    assert not core.verify_password("wrong", stored)


def test_hashes_are_salted():
    assert core.hash_password("same", iterations=1000) != core.hash_password("same", iterations=1000)


def test_malformed_hash_is_rejected():
    assert not core.verify_password("x", "not-a-hash")
    assert not core.verify_password("x", "md5$1$a$b")


def test_check_login_is_case_insensitive_on_username():
    users = {"Admin": core.hash_password("pw-12345", iterations=1000)}
    assert core.check_login(users, "admin", "pw-12345") == "Admin"
    assert core.check_login(users, "ADMIN", "pw-12345") == "Admin"
    assert core.check_login(users, "admin", "nope") is None
    assert core.check_login(users, "nobody", "pw-12345") is None


# ---- core data and models ---------------------------------------------------
@pytest.fixture(scope="module")
def data():
    return core.load_data()


def test_data_and_models(data):
    assert len(data.customers) == 5000
    assert len(data.campaigns) == 5000
    assert len(data.models.campaign_features) == 14
    assert data.models.seg_features == ["monthly_spend_inr", "tenure_months",
                                        "avg_data_usage_gb", "customer_lifetime_value_inr"]
    assert data.customers["predicted_churn_risk"].between(0, 1).all()


def test_kpis_match_raw_data(data):
    k = core.build_dashboard(data, {})["kpis"]["campaign"]
    assert k["converted"] == 188
    assert k["revenue_inr"] == pytest.approx(104181.78, rel=1e-6)
    assert k["conversion_rate"] == pytest.approx(3.76)
    assert k["roas"] == pytest.approx(11.73, abs=0.01)


def test_filters_narrow_results_and_unknown_values_are_ignored(data):
    all_total = core.build_dashboard(data, {})["kpis"]["customers"]["total"]
    region = data.options["regions"][0]
    narrowed = core.build_dashboard(data, {"region": region})["kpis"]["customers"]["total"]
    assert 0 < narrowed < all_total
    assert core.build_dashboard(data, {"region": "Atlantis"})["kpis"]["customers"]["total"] == all_total


def test_calibration_fixes_balanced_weight_bias(data):
    assert core.calibrate_conversion(0.5, 0.0376) == pytest.approx(0.0376, rel=1e-6)
    assert 0.01 < float(data.conversion_matrix.values.mean()) < 0.10


def test_single_prediction_shape(data):
    values = {name: float(default) for name, _l, _lo, _hi, default in core.CUSTOMER_FIELDS}
    out = core.score_single_customer(data.models, values)
    assert 0 <= out["churn_risk"] <= 1
    assert out["churn_category"] in {"Low", "Medium", "High"}


# ---- Streamlit UI -------------------------------------------------------------
def core_max_failures():
    return 5  # must match MAX_FAILED_LOGINS in streamlit_app.py


def _button(at, label):
    return next(b for b in at.button if b.label == label)


def _login(at, user="admin", pw=PASSWORD):
    at.text_input[0].input(user)
    at.text_input[1].input(pw)
    _button(at, "Sign in").click().run()
    return at


def test_login_page_shown_when_anonymous():
    at = AppTest.from_file(APP, default_timeout=180).run()
    assert not at.exception
    assert len(at.text_input) == 2
    assert not at.sidebar.radio


def test_wrong_password_shows_error():
    at = AppTest.from_file(APP, default_timeout=180).run()
    _login(at, pw="wrong-password")
    assert any("Invalid username or password" in e.value for e in at.error)


def test_lockout_after_repeated_failures():
    at = AppTest.from_file(APP, default_timeout=180).run()
    for _ in range(core_max_failures()):
        _login(at, user="lockout_user", pw="bad-password-1")
        assert any("Invalid username or password" in e.value for e in at.error)
    _login(at, user="lockout_user", pw="bad-password-1")   # the attempt after the limit
    assert any("Too many failed attempts" in e.value for e in at.error)


def test_full_user_journey():
    at = AppTest.from_file(APP, default_timeout=240).run()
    _login(at)
    assert not at.exception, at.exception
    assert any("Marketing" in h.value for h in at.header)
    assert len(at.metric) >= 8

    at.sidebar.radio[0].set_value("Predict").run()
    assert any("Predictive models" in h.value for h in at.header)
    _button(at, "Run prediction").click().run()
    assert not at.exception
    assert any(m.label == "Predicted churn risk" for m in at.metric)
    assert any(m.label == "Conversion estimate" for m in at.metric)

    at.sidebar.radio[0].set_value("Customer scores").run()
    assert any("Customer scores" in h.value for h in at.header)
    assert len(at.dataframe) == 1

    _button(at, "Log out").click().run()
    assert not at.sidebar.radio
    assert len(at.text_input) == 2
