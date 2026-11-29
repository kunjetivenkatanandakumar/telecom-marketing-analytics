# Telecom Marketing Analytics - Streamlit app

The dashboard, predictive models and login from the Flask version, rebuilt for Streamlit.
Deploy it to Streamlit Community Cloud (free) or run it locally.

## Files

| File | Purpose |
|---|---|
| `streamlit_app.py` | The app: login, dashboard, predict, customer scores (entry point) |
| `telecom_core.py` | Data cleaning, KPIs, models, password hashing (no web-framework code) |
| `make_password_hash.py` | Creates password hashes for user accounts |
| `data/`, `models/` | CSVs and trained `.joblib` models |
| `.streamlit/config.toml` | Theme and settings |
| `.streamlit/secrets.toml` | **Local only**: accounts and optional Power BI link (git-ignored) |
| `requirements.txt` | Dependencies (scikit-learn pinned to 1.7.2 to match the saved models) |
| `tests/test_streamlit_app.py` | 13 tests, including headless UI tests of login, navigation and prediction |

## 1. Run locally

```bash
python -m venv .venv
source .venv/bin/activate              # Windows: .venv\Scripts\activate
pip install -r requirements.txt
streamlit run streamlit_app.py         # opens http://localhost:8501
```

Login: **admin** / **Admin@12345** (defined in `.streamlit/secrets.toml`).

Run the tests with `python -m pytest -q`.

## 2. Deploy to Streamlit Community Cloud

1. **Push the project to GitHub.** Make sure `.streamlit/secrets.toml` is *not* committed
   (`.gitignore` already excludes it). The repo can be public or private. The model file is about
   36 MB, which is under GitHub's 100 MB per-file limit.
2. Go to <https://share.streamlit.io>, click **Create app**, then **Deploy a public app from GitHub**
   (or sign in for a private repo).
3. Set:
   - **Repository / branch:** your repo and branch
   - **Main file path:** `streamlit_app.py`
   - **Python version:** **3.12** (in *Advanced settings*). Python 3.11 to 3.13 work with the pinned scikit-learn.
4. In **Advanced settings → Secrets**, paste the accounts (and optionally the Power BI link):

   ```toml
   [auth.users]
   admin = "pbkdf2_sha256$600000$..."   # copy the line from .streamlit/secrets.toml

   # POWERBI_EMBED_URL = "https://app.powerbi.com/view?r=..."
   ```

5. Click **Deploy**. The first start takes a minute while the models load. After that the app opens quickly.

**Change the default password before sharing the link.** Generate a new hash and replace the admin line:

```bash
python make_password_hash.py admin
```

### Adding or changing users

Accounts are kept in the app's Secrets, not in a database. Community Cloud's file system is
temporary, so a database would be lost on restart. To add a user:

1. Run `python make_password_hash.py <username>` and enter a password (8+ characters).
2. Paste the printed line under `[auth.users]` in the app's **Settings → Secrets**.
3. Save. The app restarts with the new account.

Passwords are stored as salted PBKDF2-SHA256 hashes (600,000 iterations), never in plain text.

## 3. Power BI report (optional)

The original `telecom.pbix` runs only in Power BI Desktop or Power BI Service. To show it on the Dashboard:

1. Publish the report to Power BI Service.
2. Create an embed link (**File → Embed report → Publish to web**, or your organisation's secure embed).
   Note that *Publish to web* links are public, so anyone with the link can view the report without logging in.
   Use secure embedding if the data is confidential.
3. Add `POWERBI_EMBED_URL = "..."` to the app's Secrets.

## 4. Behaviour and limits

- **Login lockout:** after 5 failed sign-ins for a username, that username is locked for 5 minutes.
  The counter is shared by all visitors of the running app and resets when the app restarts.
- **Sessions:** a user stays signed in until they log out or the browser session ends.
- **Memory:** loading the data and models uses about 235 MB, measured on the bundled data.
  Community Cloud's free tier provides about 1 GB, so the app should fit. Check the app's logs if it restarts.
- **Sleeping:** free Community Cloud apps sleep after a period with no visitors. The next visit wakes them, and loading takes a short while.
- **No write access:** the app only reads data and never changes it, so it needs no database.

## 5. Model quality

The churn model has R² = −0.05 and the campaign conversion model has ROC-AUC = 0.46.
The Predict page shows these figures next to the predictions. Read the notes on that page before using the outputs.
See the earlier README for the full analysis and the reconstructed KPI definitions.
