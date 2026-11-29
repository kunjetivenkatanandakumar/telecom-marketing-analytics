"""
Telecom Marketing Analytics - Streamlit app.

Entry point for Streamlit Community Cloud and local runs:
    streamlit run streamlit_app.py

Accounts are read from Streamlit secrets ([auth.users], name = salted PBKDF2 hash).
Create a hash with:  python make_password_hash.py
"""
import time

import pandas as pd
import plotly.express as px
import streamlit as st
import streamlit.components.v1 as components

import telecom_core as core

st.set_page_config(page_title="Telecom Analytics", page_icon="📡", layout="wide")

MAX_FAILED_LOGINS = 5
LOCKOUT_SECONDS = 300
COLOR = "#118DFF"
PALETTE = ["#118DFF", "#12239E", "#E66C37", "#6B007B", "#E044A7", "#744EC2", "#D9B300", "#D64550"]
PAGES = ["Dashboard", "Predict", "Customer scores"]
CUSTOMER_COLUMNS = {
    "customer_id": "Customer",
    "region": "Region",
    "customer_segment": "Segment",
    "subscription_type": "Subscription",
    "customer_lifetime_value_inr": "CLV (INR)",
    "churn_risk_score": "Recorded risk",
    "predicted_churn_risk": "Predicted risk",
    "predicted_risk_category": "Risk",
    "ml_segment": "ML segment",
}


# ---------------------------------------------------------------------------
# Shared resources
# ---------------------------------------------------------------------------
@st.cache_resource(show_spinner="Loading data and models...")
def get_data() -> core.Data:
    return core.load_data()


@st.cache_resource
def failed_login_log() -> dict:
    """Failed-login timestamps per username. Shared by all sessions in this process."""
    return {}


def get_users() -> dict[str, str]:
    try:
        return dict(st.secrets["auth"]["users"])
    except Exception:  # secrets file missing or [auth.users] not defined
        return {}


def get_setting(name: str, default: str = "") -> str:
    try:
        return str(st.secrets.get(name, default)).strip()
    except Exception:
        return default


# ---------------------------------------------------------------------------
# Login
# ---------------------------------------------------------------------------
def login_page() -> None:
    st.title("📡 Telecom Marketing Analytics")
    st.caption("Sign in to view the dashboard and predictive models.")

    users = get_users()
    if not users:
        st.error("No login accounts are configured. Add them under [auth.users] "
                 "in the app's Secrets (see README).")
        st.stop()

    _, mid, _ = st.columns([1, 1.2, 1])
    with mid, st.form("login_form"):
        username = st.text_input("Username", autocomplete="username")
        password = st.text_input("Password", type="password", autocomplete="current-password")
        submitted = st.form_submit_button("Sign in", type="primary", width="stretch")

    if not submitted:
        return

    key = username.strip().lower()
    log = failed_login_log()
    now = time.time()
    recent = [t for t in log.get(key, []) if now - t < LOCKOUT_SECONDS]
    log[key] = recent
    if len(recent) >= MAX_FAILED_LOGINS:
        st.error("Too many failed attempts. Please wait a few minutes and try again.")
        return

    canonical = core.check_login(users, username, password)
    if canonical:
        log.pop(key, None)
        st.session_state["user"] = canonical
        st.rerun()
    log[key].append(now)
    st.error("Invalid username or password.")


# ---------------------------------------------------------------------------
# Chart helpers
# ---------------------------------------------------------------------------
def _layout(fig, height: int = 330):
    fig.update_layout(height=height, margin=dict(l=10, r=10, t=45, b=10),
                      xaxis_title=None, yaxis_title=None, showlegend=False)
    return fig


def bar(series: dict, title: str, color: str = COLOR):
    fig = px.bar(x=series["labels"], y=series["values"], title=title)
    fig.update_traces(marker_color=color)
    return _layout(fig)


def line(series: dict, title: str, color: str = COLOR):
    fig = px.line(x=series["labels"], y=series["values"], title=title, markers=True)
    fig.update_traces(line_color=color)
    return _layout(fig)


def donut(series: dict, title: str):
    fig = px.pie(names=series["labels"], values=series["values"], title=title, hole=0.5,
                 color_discrete_sequence=PALETTE)
    fig.update_layout(height=330, margin=dict(l=10, r=10, t=45, b=10), showlegend=True)
    return fig


def show(fig) -> None:
    st.plotly_chart(fig, width="stretch")


# ---------------------------------------------------------------------------
# Dashboard
# ---------------------------------------------------------------------------
def dashboard_page(data: core.Data) -> None:
    st.header("Marketing & customer dashboard")

    f_cols = st.columns(4)
    choices = {}
    for col, (key, label, options) in zip(f_cols, [
        ("region", "Region", data.options["regions"]),
        ("segment", "Customer segment", data.options["segments"]),
        ("channel", "Channel", data.options["channels"]),
        ("campaign_type", "Campaign type", data.options["campaign_types"]),
    ]):
        with col:
            picked = st.selectbox(label, ["All"] + options, key=f"filter_{key}")
            choices[key] = "" if picked == "All" else picked

    summary = core.build_dashboard(data, choices)
    k, ch = summary["kpis"], summary["charts"]
    c, cu, r = k["campaign"], k["customers"], k["retention"]

    st.subheader("Campaign performance")
    m = st.columns(4)
    m[0].metric("Interactions", f"{c['interactions']:,}")
    m[1].metric("Delivery rate", f"{c['delivery_rate']:.1f}%")
    m[2].metric("Open rate", f"{c['open_rate']:.1f}%", help="Opened ÷ delivered interactions")
    m[3].metric("Conversion rate", f"{c['conversion_rate']:.2f}%", help=f"{c['converted']:,} converted")
    m = st.columns(4)
    m[0].metric("Revenue", f"₹{c['revenue_inr'] or 0:,.0f}")
    m[1].metric("Campaign cost", f"{c['cost'] or 0:,.2f}",
                help="As recorded in the data file; its currency unit is not stated.")
    m[2].metric("ROAS", f"{c['roas'] or 0:.2f}x", help="Revenue ÷ campaign cost")
    m[3].metric("Unsubscribe rate", f"{c['unsubscribe_rate']:.2f}%")

    a, b = st.columns(2)
    with a:
        show(bar(ch["roas"], "ROAS by campaign type"))
    with b:
        show(bar(ch["channel_conv"], "Conversion rate by channel (%)", PALETTE[1]))
    a, b = st.columns(2)
    with a:
        show(line(ch["revenue_trend"], "Monthly revenue (INR)", PALETTE[2]))
    with b:
        show(bar(ch["conversions_trend"], "Monthly conversions", PALETTE[3]))

    st.subheader("Customer segmentation")
    m = st.columns(4)
    m[0].metric("Customers", f"{cu['total']:,}")
    m[1].metric("Average CLV", f"₹{cu['avg_clv_inr'] or 0:,.0f}")
    m[2].metric("Avg monthly spend", f"₹{cu['avg_monthly_spend_inr'] or 0:,.0f}")
    m[3].metric("Avg tenure", f"{cu['avg_tenure_months'] or 0:.1f} months")
    m = st.columns(3)
    m[0].metric("App adoption", f"{cu['app_adoption_rate']:.1f}%")
    m[1].metric("Avg data usage", f"{cu['avg_data_usage_gb'] or 0:.1f} GB")
    m[2].metric("Autopay", f"{cu['autopay_rate']:.1f}%")
    a, b = st.columns(2)
    with a:
        show(bar(ch["segment_clv"], "Average CLV by segment (INR)", PALETTE[4]))
    with b:
        show(donut(ch["subscription_mix"], "Subscription mix"))

    st.subheader("Retention & risk")
    m = st.columns(5)
    m[0].metric("Avg churn risk", f"{r['avg_churn_risk'] or 0:.3f}", help="Recorded score, 0 to 1")
    m[1].metric("High-risk customers", f"{r['high_risk_customers']:,}", help="Recorded score ≥ 0.60")
    m[2].metric("Complaint rate", f"{r['complaint_rate']:.1f}%", help="At least one complaint in 90 days")
    m[3].metric("Total complaints", f"{r['total_complaints']:,}")
    m[4].metric("Low satisfaction", f"{r['low_satisfaction_rate']:.1f}%", help="Score 1 or 2 of 5")
    a, b = st.columns(2)
    with a:
        show(bar(ch["segment_churn"], "Average churn risk by segment", PALETTE[6]))
    with b:
        show(bar(ch["churn_hist"], "Churn risk distribution", PALETTE[5]))
    a, b = st.columns(2)
    with a:
        show(bar(ch["region_complaints"], "Complaint rate by region (%)", PALETTE[7]))
    with b:
        show(bar(ch["satisfaction"], "Network satisfaction (customers per score)", PALETTE[0]))

    embed_url = get_setting("POWERBI_EMBED_URL")
    with st.expander("Power BI report", expanded=bool(embed_url)):
        if embed_url:
            components.iframe(embed_url, height=720, scrolling=True)
        else:
            st.info("Set POWERBI_EMBED_URL in the app's Secrets to show your published Power BI report here. "
                    "The charts above reproduce the report's pages.")


# ---------------------------------------------------------------------------
# Predict
# ---------------------------------------------------------------------------
INTEGER_FIELDS = {"monthly_spend_inr", "tenure_months", "customer_lifetime_value_inr",
                  "complaints_90d", "support_calls_90d", "network_satisfaction_score"}


def predict_page(data: core.Data) -> None:
    st.header("Predictive models")
    st.caption("Enter a customer profile to score churn risk and segment, "
               "and pick a campaign to estimate its conversion.")

    with st.form("predict_form"):
        values: dict[str, float] = {}
        cols = st.columns(3)
        for i, (name, label, lo, hi, default) in enumerate(core.CUSTOMER_FIELDS):
            with cols[i % 3]:
                if name in INTEGER_FIELDS:
                    values[name] = st.number_input(label, min_value=int(lo), max_value=int(hi),
                                                   value=int(default), step=1)
                else:
                    values[name] = st.number_input(label, min_value=float(lo), max_value=float(hi),
                                                   value=float(default), step=0.1)
        c1, c2 = st.columns(2)
        ctype = c1.selectbox("Campaign type", data.options["campaign_types"])
        channel = c2.selectbox("Channel", data.options["channels"])
        run = st.form_submit_button("Run prediction", type="primary")

    if run:
        scored = core.score_single_customer(data.models, {k: float(v) for k, v in values.items()})
        segment = data.segment_names.get(scored["segment_id"], f"cluster {scored['segment_id']}")
        conversion = core.calibrate_conversion(
            core.predict_conversion_raw(data.models, ctype, channel), data.base_rate)

        st.subheader("Result")
        m = st.columns(3)
        m[0].metric("Predicted churn risk", f"{scored['churn_risk']:.3f}",
                    help="Low < 0.30 · Medium 0.30–0.60 · High ≥ 0.60")
        m[0].markdown(f"Category: **{scored['churn_category']}**")
        m[1].metric("ML segment", segment)
        m[2].metric("Conversion estimate", f"{conversion * 100:.2f}%",
                    help=f"Adjusted to the base rate of {data.base_rate * 100:.2f}%")

    st.subheader("Model quality: read before relying on predictions")
    ev = data.churn_eval
    st.markdown(
        f"- **Churn risk model:** held-out R² = **{ev['r2']:.3f}**, MAE = {ev['mae']:.3f} "
        f"on {ev['n']:,} test customers. An R² below 0 means it predicts worse than the average customer. "
        "Recorded churn scores are almost uncorrelated with spend, tenure, complaints, support calls and "
        "satisfaction (|r| < 0.02), so these inputs cannot explain them.\n"
        f"- **Campaign conversion model:** ROC-AUC = **{core.CAMPAIGN_MODEL_NOTES['roc_auc']}** "
        "(0.5 is random guessing). It uses only campaign type and channel. Raw scores averaged about 44%, "
        f"so they are rescaled to the real base rate of {data.base_rate * 100:.2f}%.\n"
        "- **ML segments** come from K-Means on spend, tenure, data usage and lifetime value "
        "(silhouette ≈ 0.28, a weak but usable separation)."
    )

    st.subheader("Conversion estimate by campaign type × channel (%)")
    mat = data.conversion_matrix.mul(100).round(2)
    fig = px.imshow(mat.values, x=list(mat.columns), y=list(mat.index), text_auto=".2f",
                    color_continuous_scale="Blues", aspect="auto", labels=dict(color="%"))
    fig.update_layout(height=380, margin=dict(l=10, r=10, t=10, b=10))
    show(fig)


# ---------------------------------------------------------------------------
# Customer scores
# ---------------------------------------------------------------------------
def customers_page(data: core.Data) -> None:
    st.header("Customer scores")
    st.caption("Every customer scored by the churn-risk model and K-Means segmentation.")

    f1, f2 = st.columns([1, 2])
    risk = f1.selectbox("Predicted risk", ["All", "Low", "Medium", "High"])
    query = f2.text_input("Customer ID contains", placeholder="e.g. CUST0015")

    view = data.customers
    if risk != "All":
        view = view[view["predicted_risk_category"] == risk]
    if query.strip():
        view = view[view["customer_id"].str.contains(query.strip(), case=False, regex=False)]

    st.write(f"**{len(view):,}** matching customers")
    table = view[list(CUSTOMER_COLUMNS)].rename(columns=CUSTOMER_COLUMNS)
    st.dataframe(table, width="stretch", height=520, hide_index=True,
                 column_config={"CLV (INR)": st.column_config.NumberColumn(format="%d"),
                                "Recorded risk": st.column_config.NumberColumn(format="%.3f"),
                                "Predicted risk": st.column_config.NumberColumn(format="%.3f")})
    st.download_button("Download CSV", data=table.to_csv(index=False).encode("utf-8"),
                       file_name="customer_predictions.csv", mime="text/csv")


# ---------------------------------------------------------------------------
# App shell
# ---------------------------------------------------------------------------
def main() -> None:
    if "user" not in st.session_state:
        login_page()
        return

    try:
        data = get_data()
    except FileNotFoundError as exc:
        st.error(f"Data is missing: {exc}")
        st.stop()

    with st.sidebar:
        st.markdown(f"**Signed in as** {st.session_state['user']}")
        page = st.radio("Go to", PAGES, key="page")
        if st.button("Log out", width="stretch"):
            st.session_state.clear()
            st.rerun()

    if page == "Dashboard":
        dashboard_page(data)
    elif page == "Predict":
        predict_page(data)
    else:
        customers_page(data)


main()
