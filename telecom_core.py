"""
Core logic for the Telecom Marketing Analytics app (no web-framework imports).

* Password hashing for login accounts (PBKDF2-SHA256, standard library only).
* Data cleaning, KPI calculations and chart series for the dashboard.
* The three trained models: churn risk, customer segmentation and campaign conversion.
"""
from __future__ import annotations

import hashlib
import hmac
import secrets
from dataclasses import dataclass
from pathlib import Path

import joblib
import numpy as np
import pandas as pd

BASE_DIR = Path(__file__).resolve().parent
DATA_DIR = BASE_DIR / "data"
MODEL_DIR = BASE_DIR / "models"

# Notebook thresholds: Low < 0.30 <= Medium < 0.60 <= High
CHURN_BINS = (0.30, 0.60)
TIER_NAMES_4 = ["Low value", "Mid value", "Growing", "Premium"]
FILTER_KEYS = ("region", "segment", "channel", "campaign_type")

# Metrics recorded when the campaign model was trained (preditive_modeling.ipynb).
CAMPAIGN_MODEL_NOTES = {"roc_auc": 0.46, "precision_converted": 0.03, "recall_converted": 0.29}

# name, label, min, max, default
CUSTOMER_FIELDS = [
    ("monthly_spend_inr", "Monthly spend (INR)", 0, 50_000, 700),
    ("tenure_months", "Tenure (months)", 0, 240, 24),
    ("avg_data_usage_gb", "Avg data usage (GB / month)", 0, 500, 12),
    ("customer_lifetime_value_inr", "Customer lifetime value (INR)", 0, 10_000_000, 30_000),
    ("complaints_90d", "Complaints in last 90 days", 0, 100, 0),
    ("support_calls_90d", "Support calls in last 90 days", 0, 100, 1),
    ("network_satisfaction_score", "Network satisfaction (1 = poor, 5 = excellent)", 1, 5, 3),
]


# ---------------------------------------------------------------------------
# Password hashing
# ---------------------------------------------------------------------------
PBKDF2_ITERATIONS = 600_000


def hash_password(password: str, iterations: int = PBKDF2_ITERATIONS) -> str:
    """Return 'pbkdf2_sha256$<iterations>$<salt>$<hex digest>'."""
    salt = secrets.token_hex(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt.encode("utf-8"), iterations)
    return f"pbkdf2_sha256${iterations}${salt}${digest.hex()}"


def verify_password(password: str, stored: str) -> bool:
    try:
        algorithm, iterations, salt, expected = stored.split("$")
        if algorithm != "pbkdf2_sha256":
            return False
        digest = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt.encode("utf-8"), int(iterations))
    except (ValueError, TypeError):
        return False
    return hmac.compare_digest(digest.hex(), expected)


def check_login(users: dict[str, str], username: str, password: str) -> str | None:
    """Return the canonical username on success, else None. Usernames are case-insensitive."""
    wanted = username.strip().lower()
    for name, stored in users.items():
        if name.strip().lower() == wanted:
            return name if verify_password(password, stored) else None
    # Spend similar time on unknown users so response timing does not reveal account names.
    verify_password(password, _DUMMY_HASH)
    return None


_DUMMY_HASH = hash_password("dummy-password-for-timing")


# ---------------------------------------------------------------------------
# Models
# ---------------------------------------------------------------------------
def _feature_names(estimator, label: str) -> list[str]:
    names = getattr(estimator, "feature_names_in_", None)
    if names is None:
        raise RuntimeError(f"{label} has no feature names. Re-train and save it from a DataFrame.")
    return list(names)


class Models:
    """Loads the three trained models. Feature lists come from the fitted estimators,
    because the notebook's *_features.joblib exports are stale."""

    def __init__(self, model_dir: Path = MODEL_DIR):
        self.churn = joblib.load(model_dir / "churn_risk_model.joblib")
        self.kmeans = joblib.load(model_dir / "customer_segmentation_model.joblib")
        self.scaler = joblib.load(model_dir / "customer_scaler.joblib")
        self.campaign = joblib.load(model_dir / "campaign_conversion_model.joblib")
        self.churn_features = _feature_names(self.churn, "churn model")
        self.seg_features = _feature_names(self.scaler, "segmentation scaler")
        self.campaign_features = _feature_names(self.campaign, "campaign model")


def predict_churn(models: Models, frame: pd.DataFrame) -> np.ndarray:
    return np.clip(models.churn.predict(frame[models.churn_features]), 0.0, 1.0)


def predict_segment(models: Models, frame: pd.DataFrame) -> np.ndarray:
    scaled = models.scaler.transform(frame[models.seg_features])
    return models.kmeans.predict(scaled).astype(int)


def churn_category(score: float) -> str:
    if score < CHURN_BINS[0]:
        return "Low"
    if score < CHURN_BINS[1]:
        return "Medium"
    return "High"


def campaign_row(models: Models, campaign_type: str, channel: str) -> pd.DataFrame:
    row = pd.DataFrame(0, index=[0], columns=models.campaign_features)
    for col in (f"campaign_type_{campaign_type}", f"channel_{channel}"):
        if col in row.columns:
            row.loc[0, col] = 1
    return row


def predict_conversion_raw(models: Models, campaign_type: str, channel: str) -> float:
    return float(models.campaign.predict_proba(campaign_row(models, campaign_type, channel))[0, 1])


def calibrate_conversion(raw: float, base_rate: float) -> float:
    """Undo class_weight='balanced' bias with the standard prior correction.
    Raw scores from the notebook average ~44%; this maps them back to the real base rate."""
    raw = min(max(float(raw), 1e-6), 1 - 1e-6)
    odds = raw / (1 - raw) * base_rate / (1 - base_rate)
    return odds / (1 + odds)


def segment_names(scored: pd.DataFrame) -> dict[int, str]:
    order = (scored.groupby("segment_id")["customer_lifetime_value_inr"]
             .mean().sort_values().index.tolist())
    names = {}
    for rank, cluster in enumerate(order):
        tier = TIER_NAMES_4[rank] if len(order) == len(TIER_NAMES_4) else f"Tier {rank + 1}"
        names[int(cluster)] = f"{tier} (cluster {int(cluster)})"
    return names


# ---------------------------------------------------------------------------
# Data
# ---------------------------------------------------------------------------
def _yes(series: pd.Series) -> pd.Series:
    return series.astype(str).str.strip().str.lower().eq("yes").astype(int)


def _evaluate_churn(path: Path) -> dict | None:
    if not path.exists():
        return None
    d = pd.read_csv(path)
    actual, predicted = d["Actual_Risk_Score"], d["Predicted_Risk_Score"]
    resid = actual - predicted
    ss_tot = ((actual - actual.mean()) ** 2).sum()
    return {
        "n": int(len(d)),
        "mae": float(resid.abs().mean()),
        "rmse": float(np.sqrt((resid ** 2).mean())),
        "r2": float(1 - (resid ** 2).sum() / ss_tot) if ss_tot else float("nan"),
    }


@dataclass
class Data:
    customers: pd.DataFrame
    campaigns: pd.DataFrame
    models: Models
    options: dict[str, list[str]]
    segment_names: dict[int, str]
    conversion_matrix: pd.DataFrame   # campaign_type x channel, calibrated (0-1)
    base_rate: float
    churn_eval: dict | None


def load_data(data_dir: Path = DATA_DIR, model_dir: Path = MODEL_DIR) -> Data:
    customers = pd.read_csv(data_dir / "customers.csv").drop_duplicates().reset_index(drop=True)
    campaigns = pd.read_csv(data_dir / "campaigns.csv").drop_duplicates().reset_index(drop=True)

    customers["app_user_flag"] = _yes(customers["app_user"])
    customers["autopay_flag"] = _yes(customers["autopay_enabled"])
    customers["has_complaint"] = (customers["complaints_90d"] > 0).astype(int)
    customers["low_satisfaction"] = (customers["network_satisfaction_score"] <= 2).astype(int)

    campaigns["event_date"] = pd.to_datetime(campaigns["event_date"], errors="coerce")
    campaigns["month"] = campaigns["event_date"].dt.strftime("%Y-%m")
    campaigns["delivered"] = _yes(campaigns["delivery_status"])
    campaigns["opened_flag"] = _yes(campaigns["opened"])
    campaigns["converted_flag"] = _yes(campaigns["converted"])
    campaigns["unsubscribed"] = _yes(campaigns["unsubscribe_flag"])
    for col in ("conversion_revenue_inr", "campaign_cost_inr"):
        campaigns[col] = pd.to_numeric(campaigns[col], errors="coerce").fillna(0.0)

    models = Models(model_dir)
    customers["predicted_churn_risk"] = predict_churn(models, customers).round(3)
    customers["predicted_risk_category"] = customers["predicted_churn_risk"].apply(churn_category)
    customers["segment_id"] = predict_segment(models, customers)
    names = segment_names(customers)
    customers["ml_segment"] = customers["segment_id"].map(names)

    campaigns = campaigns.merge(customers[["customer_id", "region", "customer_segment"]],
                                on="customer_id", how="left")

    options = {
        "regions": sorted(customers["region"].dropna().unique().tolist()),
        "segments": sorted(customers["customer_segment"].dropna().unique().tolist()),
        "channels": sorted(campaigns["channel"].dropna().unique().tolist()),
        "campaign_types": sorted(campaigns["campaign_type"].dropna().unique().tolist()),
    }

    base_rate = float(campaigns["converted_flag"].mean())
    matrix = pd.DataFrame(index=options["campaign_types"], columns=options["channels"], dtype=float)
    for ctype in options["campaign_types"]:
        for channel in options["channels"]:
            matrix.loc[ctype, channel] = calibrate_conversion(
                predict_conversion_raw(models, ctype, channel), base_rate)

    return Data(
        customers=customers, campaigns=campaigns, models=models, options=options,
        segment_names=names, conversion_matrix=matrix, base_rate=base_rate,
        churn_eval=_evaluate_churn(data_dir / "churn_predictions.csv"),
    )


# ---------------------------------------------------------------------------
# Dashboard calculations
# ---------------------------------------------------------------------------
def apply_filters(data: Data, f: dict[str, str]):
    cust, camp = data.customers, data.campaigns
    if f.get("region") in data.options["regions"]:
        cust, camp = cust[cust.region == f["region"]], camp[camp.region == f["region"]]
    if f.get("segment") in data.options["segments"]:
        cust = cust[cust.customer_segment == f["segment"]]
        camp = camp[camp.customer_segment == f["segment"]]
    if f.get("channel") in data.options["channels"]:
        camp = camp[camp.channel == f["channel"]]
    if f.get("campaign_type") in data.options["campaign_types"]:
        camp = camp[camp.campaign_type == f["campaign_type"]]
    return cust, camp


def _safe_div(a: float, b: float) -> float:
    return float(a) / float(b) if b else 0.0


def _pct(x) -> float:
    return 0.0 if pd.isna(x) else round(float(x) * 100, 2)


def _num(x, nd: int = 2):
    return None if x is None or pd.isna(x) else round(float(x), nd)


def _series(s: pd.Series, nd: int = 2, pct: bool = False) -> dict:
    vals = [(_pct(v) if pct else _num(v, nd)) for v in s.values]
    return {"labels": [str(i) for i in s.index], "values": vals}


def build_dashboard(data: Data, f: dict[str, str]) -> dict:
    cust, camp = apply_filters(data, f)
    delivered = camp[camp["delivered"] == 1]
    revenue = camp["conversion_revenue_inr"].sum()
    cost = camp["campaign_cost_inr"].sum()

    kpis = {
        "campaign": {
            "interactions": int(len(camp)),
            "delivery_rate": _pct(camp["delivered"].mean()),
            "open_rate": _pct(_safe_div(delivered["opened_flag"].sum(), len(delivered))),
            "conversion_rate": _pct(camp["converted_flag"].mean()),
            "converted": int(camp["converted_flag"].sum()),
            "revenue_inr": _num(revenue, 2),
            "cost": _num(cost, 2),
            "roas": _num(_safe_div(revenue, cost), 2),
            "unsubscribe_rate": _pct(camp["unsubscribed"].mean()),
        },
        "customers": {
            "total": int(len(cust)),
            "avg_clv_inr": _num(cust["customer_lifetime_value_inr"].mean(), 0),
            "avg_monthly_spend_inr": _num(cust["monthly_spend_inr"].mean(), 0),
            "avg_tenure_months": _num(cust["tenure_months"].mean(), 1),
            "avg_data_usage_gb": _num(cust["avg_data_usage_gb"].mean(), 1),
            "app_adoption_rate": _pct(cust["app_user_flag"].mean()),
            "autopay_rate": _pct(cust["autopay_flag"].mean()),
        },
        "retention": {
            "avg_churn_risk": _num(cust["churn_risk_score"].mean(), 3),
            "complaint_rate": _pct(cust["has_complaint"].mean()),
            "total_complaints": int(cust["complaints_90d"].sum()),
            "low_satisfaction_rate": _pct(cust["low_satisfaction"].mean()),
            "high_risk_customers": int((cust["churn_risk_score"] >= CHURN_BINS[1]).sum()),
        },
    }

    by_type = camp.groupby("campaign_type").agg(
        revenue=("conversion_revenue_inr", "sum"), cost=("campaign_cost_inr", "sum"))
    by_type["roas"] = (by_type["revenue"] / by_type["cost"].replace(0, np.nan)).fillna(0)
    monthly = (camp.dropna(subset=["month"]).groupby("month")
               .agg(revenue=("conversion_revenue_inr", "sum"),
                    conversions=("converted_flag", "sum")).sort_index())
    by_segment = cust.groupby("customer_segment").agg(
        avg_clv=("customer_lifetime_value_inr", "mean"), avg_churn=("churn_risk_score", "mean"))
    hist_counts, _ = np.histogram(cust["churn_risk_score"], bins=np.linspace(0, 1, 11))

    charts = {
        "roas": _series(by_type["roas"]),
        "channel_conv": _series(camp.groupby("channel")["converted_flag"].mean(), pct=True),
        "revenue_trend": _series(monthly["revenue"], nd=0),
        "conversions_trend": _series(monthly["conversions"], nd=0),
        "segment_clv": _series(by_segment["avg_clv"], nd=0),
        "segment_churn": _series(by_segment["avg_churn"], nd=3),
        "churn_hist": {"labels": [f"{i / 10:.1f}-{(i + 1) / 10:.1f}" for i in range(10)],
                       "values": hist_counts.tolist()},
        "region_complaints": _series(cust.groupby("region")["has_complaint"].mean(), pct=True),
        "subscription_mix": _series(cust["subscription_type"].value_counts()),
        "satisfaction": _series(cust["network_satisfaction_score"].value_counts().sort_index()),
    }
    return {"kpis": kpis, "charts": charts}


def score_single_customer(models: Models, values: dict[str, float]) -> dict:
    frame = pd.DataFrame([values])
    churn = float(predict_churn(models, frame)[0])
    return {
        "churn_risk": round(churn, 3),
        "churn_category": churn_category(churn),
        "segment_id": int(predict_segment(models, frame)[0]),
    }
