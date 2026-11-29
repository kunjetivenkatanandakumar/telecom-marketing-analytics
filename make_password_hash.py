"""Create a password hash for [auth.users] in .streamlit/secrets.toml.

    python make_password_hash.py <username>

Prompts for the password (not echoed), then prints a TOML line to paste.
"""
import getpass
import sys

import telecom_core as core


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    username = sys.argv[1].strip()
    password = getpass.getpass("New password: ")
    if len(password) < 8:
        print("Password must be at least 8 characters.")
        return 1
    if password != getpass.getpass("Repeat password: "):
        print("Passwords do not match.")
        return 1
    print("\nPaste this under [auth.users] in .streamlit/secrets.toml (or the Cloud Secrets box):\n")
    print(f'{username} = "{core.hash_password(password)}"')
    return 0


if __name__ == "__main__":
    sys.exit(main())
