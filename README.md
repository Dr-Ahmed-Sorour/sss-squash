# S.S.S · Sorour Squash School

Very small booking site for a squash court.

- `index.html?k=<token>` – a mother's private page: this week's slots (free/busy, no names), WhatsApp booking/cancel, running balance.
- `coach.html` – coach dashboard (Supabase email login): weekly schedule, one-off changes, cancellations, payments, WhatsApp statements.
- `supabase/schema.sql` – tables, row-level security (only emails in `coaches` can read/write) and the `mom_view(token)` function, the only thing anonymous visitors can call.
- `config.js` – Supabase URL + publishable key (public by design).

Static files, no build step. Hosted on GitHub Pages.

Rules encoded: Sat/Mon/Wed, 8 slots 3:45–9:00; price per player per session; optional fixed monthly Monday price; cancel kinds `coach` and `early` are not charged, `same` is charged; court rent 130 per used slot; accounts count from `settings.start_date` plus each player's `opening_balance`.
