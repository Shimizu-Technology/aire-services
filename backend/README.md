# AIRE Ops API (Rails Backend)

## Setup

Use Ruby 3.3.14 (see `.ruby-version`).

```bash
bundle install
rails db:create db:migrate db:seed
```

## Environment Variables

Create a `.env` file:

```bash
# Clerk Authentication
CLERK_JWKS_URL=https://your-app.clerk.accounts.dev/.well-known/jwks.json
CLERK_ISSUER=https://your-app.clerk.accounts.dev
# Optional if your token template includes aud
CLERK_AUDIENCE=https://api.example.com

# Active Record Encryption
ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=<your_key>
ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=<your_key>
ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=<your_salt>

# Production only
DATABASE_URL=postgres://...
# Set to true only for one-time first-admin bootstrap on a fresh deploy
ALLOW_FIRST_USER_BOOTSTRAP=false
```

Generate encryption keys:
```bash
bin/rails db:encryption:init
```

## Run Server

```bash
rails server  # Runs on port 3000
```

## Testing

```bash
# Run all specs
bundle exec rspec

# Run specific spec file
bundle exec rspec spec/requests/api/v1/time_entries_spec.rb

# Run with verbose output
bundle exec rspec --format documentation
```

## Key Files

- `app/services/clerk_auth.rb` - JWT verification
- `app/controllers/concerns/clerk_authenticatable.rb` - Auth middleware
- `app/services/time_clock_service.rb` - Clock-in/out and overtime status logic
- `app/services/payroll/hours_report_builder.rb` - Payroll-safe hours and OT report builder
- `db/seeds.rb` - Default time categories and settings

## Local portfolio demo data

Use a new loopback PostgreSQL database whose name starts with
`aire_portfolio_demo_`. The seed runs only in Rails test mode and requires an
empty application schema. It creates fictional staff and the previous completed
Guam workweek, including approved shifts, a missing clock-out, and a manual
entry awaiting review. It also assigns work types and adds today's schedules
for the two demo clock-in accounts.

```bash
export RAILS_ENV=test
export TEST_DATABASE_URL=postgresql://127.0.0.1:5432/aire_portfolio_demo_local
bin/rails db:create db:schema:load
bin/rails runner script/local_portfolio_demo_seed.rb
```

Start the test API on loopback only. It accepts the repository's existing
`Authorization: Bearer test_token_<user_id>` authentication for synthetic
accounts. The seed prints the relevant user IDs. Avery Demo uses kiosk PIN
`6021`, and Maria Demo is the mobile clock account. The web client still
needs a local browser test harness for the signed-in Clerk state. Keep Clerk
and other provider credentials unset.

Stop the local API and drop the dedicated demo database when finished.
