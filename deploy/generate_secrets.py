"""Generate independent secrets for deploying dots-bridge to cloud platforms.

Run locally:
    python deploy/generate_secrets.py
Copy the output into your cloud provider's secret environment variables.
Do NOT commit the output to Git.
"""

from __future__ import annotations

import secrets

from cryptography.fernet import Fernet


def main() -> None:
    print(f"DOTS_BRIDGE_OWNER_KEY={secrets.token_urlsafe(32)}")
    print(f"DOTS_BRIDGE_API_KEY={secrets.token_urlsafe(32)}")
    print(f"DOTS_BRIDGE_STORAGE_KEY={Fernet.generate_key().decode()}")


if __name__ == "__main__":
    main()
