-- Turns a copy of the production database into test data. Runs in a throwaway
-- database next to production (refresh.sh), before anything leaves the server.
--
-- Every table is on one of the lists below. A table that is on none stops the
-- run: decide what is in it, then add it.

\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE plan (name text PRIMARY KEY, what text NOT NULL) ON COMMIT DROP;
INSERT INTO plan
SELECT unnest(string_to_array(trim(regexp_replace($$
  password_reset_tokens team_invitations email_change_requests revoked_sessions
  reservation_manage_tokens resource_booking_manage_tokens booking_verifications
  webhook_deliveries webhook_outbox api_keys oauth_clients
  oauth_authorization_codes oauth_grants oauth_tokens staff_login_tokens
  staff_push_tokens guest_sessions guest_auth_tokens
  loyalty_apple_device_registrations loyalty_idempotency_keys realtime_events
  push_outbox push_deliveries rate_limits restaurant_mail_outbox
  guest_mail_outbox audit_log stripe_events stripe_objects stripe_payments
  booking_events user_two_factor two_factor_backup_codes data_imports
  data_import_rows data_import_changes api_idempotency_keys calendar_feeds
  waitlist_entries reservation_change_requests guest_mail_texts
  connections newsletter_contacts
  custom_domains payment_accounts guest_payments payment_terms
  payment_attempts payment_refunds payment_disputes payment_differences
  payment_fee_returns payment_payouts vouchers voucher_entries voucher_withdrawals wallet_passes_to_empty
$$, '\s+', ' ', 'g')), ' ')), 'empty';
INSERT INTO plan
SELECT unnest(string_to_array(trim(regexp_replace($$
  _migrations areas billing_notifications billing_periods billing_status_log
  custom_roles doc_articles doc_categories loyalty_programs loyalty_rewards
  reservation_usage resource_blocks resource_categories resource_opening_hours
  resources restaurant_slug_redirects shifts tables tags user_restaurants
  staff_push_preferences events cron_heartbeats review_mail_settings sms_settings
  voucher_settings
$$, '\s+', ' ', 'g')), ' ')), 'keep';
INSERT INTO plan
SELECT unnest(string_to_array(trim(regexp_replace($$
  organisations restaurants users guests guest_accounts reservations
  event_signups resource_bookings loyalty_cards loyalty_transactions
  credit_ledger restaurant_closures restaurant_notification_settings
  staff_devices webhooks reservation_series
$$, '\s+', ' ', 'g')), ' ')), 'rewrite';

DO $$
DECLARE missing text;
BEGIN
  SELECT string_agg(t.table_name, ', ') INTO missing
  FROM information_schema.tables t LEFT JOIN plan p ON p.name = t.table_name
  WHERE t.table_schema = 'public' AND t.table_type = 'BASE TABLE' AND p.name IS NULL;
  IF missing IS NOT NULL THEN
    RAISE EXCEPTION 'staging/anonymise.sql does not know these tables: %', missing;
  END IF;
END $$;

-- No triggers and no foreign keys while the rows are changed.
SET LOCAL session_replication_role = replica;

DO $$
DECLARE t text;
BEGIN
  FOR t IN SELECT p.name FROM plan p JOIN information_schema.tables i ON i.table_schema = 'public' AND i.table_name = p.name WHERE p.what = 'empty'
  LOOP EXECUTE format('DELETE FROM %I', t); END LOOP;
END $$;

CREATE FUNCTION pg_temp.person(id uuid, part text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE part
    WHEN 'first' THEN (ARRAY['Anna','Ben','Clara','David','Elif','Finn','Greta','Hannes','Ida','Jonas','Klara','Leo','Mia','Noah','Oda','Paul'])[1 + abs(hashtext(id::text)) % 16]
    WHEN 'last' THEN (ARRAY['Ahrens','Brandt','Cordes','Dahl','Ebert','Funke','Gruber','Hartwig','Imhof','Jansen','Keller','Lorenz','Maurer','Nolte','Otten','Peters'])[1 + abs(hashtext(id::text || 'n')) % 16]
    WHEN 'mail' THEN 'p-' || left(replace(id::text, '-', ''), 12) || '@staging.example'
    WHEN 'phone' THEN '0151 ' || lpad((abs(hashtext(id::text || 'p')) % 10000000)::text, 7, '0')
  END
$$;

UPDATE guests SET first_name = pg_temp.person(id, 'first'), last_name = pg_temp.person(id, 'last'),
  email = pg_temp.person(id, 'mail'), phone = CASE WHEN phone <> '' THEN pg_temp.person(id, 'phone') ELSE phone END, notes = NULL
  WHERE email NOT LIKE '%.invalid';
UPDATE guest_accounts SET first_name = pg_temp.person(id, 'first'), last_name = pg_temp.person(id, 'last'),
  email = pg_temp.person(id, 'mail'), phone = '', password_hash = NULL;
UPDATE event_signups SET first_name = pg_temp.person(id, 'first'), last_name = pg_temp.person(id, 'last'),
  email = pg_temp.person(id, 'mail'), phone = '', notes = NULL;
UPDATE reservations SET notes = NULL, occasion = NULL, custom_fields = NULL;
UPDATE resource_bookings SET notes = NULL;
UPDATE loyalty_cards SET admin_notes = NULL, qr_token = md5(random()::text || id::text);
UPDATE loyalty_transactions SET note = NULL;
UPDATE credit_ledger SET note = NULL, stripe_ref = NULL, stripe_payment_intent = NULL;
UPDATE restaurant_closures SET note = NULL;
UPDATE restaurant_notification_settings SET recipients = '[]'::jsonb;
UPDATE staff_devices SET fingerprint = 'staging-' || id::text, name = 'Gerät ' || left(id::text, 4);
UPDATE webhooks SET active = false, name = 'Webhook ' || left(id::text, 4), url = 'https://staging.example/webhook', secret = md5(random()::text), headers = '{}'::jsonb, last_error = NULL;
-- Columns that production may not have yet: free text about people, numbers, and
-- the key a webhook was made with, because the keys are gone.
DO $$
DECLARE c text[];
BEGIN
  FOREACH c SLICE 1 IN ARRAY ARRAY[
    ['webhooks', 'api_key_id'], ['guests', 'allergies'], ['reservations', 'phone'],
    ['reservation_series', 'notes'], ['reservation_series', 'occasion'],
    ['reservation_series', 'phone'], ['credit_ledger', 'recipient']
  ] LOOP
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = c[1] AND column_name = c[2]) THEN
      EXECUTE format('UPDATE %I SET %I = NULL', c[1], c[2]);
    END IF;
  END LOOP;
END $$;
UPDATE organisations SET name = 'Betrieb ' || left(id::text, 4), billing_email = pg_temp.person(id, 'mail'),
  stripe_customer_id = NULL, stripe_subscription_id = NULL, stripe_subscription_status = NULL;
UPDATE restaurants SET owner_email = pg_temp.person(id, 'mail'), email = pg_temp.person(id, 'mail'),
  phone = pg_temp.person(id, 'phone'), address = 'Musterweg 1', impressum = NULL, impressum_url = NULL,
  privacy_url = NULL, terms_url = NULL, custom_domain = NULL;
-- One password for every account, from refresh.sh (kept in the vault).
UPDATE users SET first_name = pg_temp.person(id, 'first'), last_name = pg_temp.person(id, 'last'),
  email = pg_temp.person(id, 'mail'), password_hash = :'password_hash';
-- One known address per level, for logging in.
UPDATE users SET email = 'admin@staging.example' WHERE id = (SELECT id FROM users WHERE role = 'platform_admin' ORDER BY created_at LIMIT 1);
UPDATE users SET email = 'owner@staging.example' WHERE id = (SELECT id FROM users WHERE role = 'org_owner' ORDER BY created_at LIMIT 1);

-- The proof: no address of a real mailbox is left in any text or JSON column.
-- Texts of the booking pages may name our own. Help articles are public.
DO $$
DECLARE c record; n bigint; bad text := '';
BEGIN
  FOR c IN SELECT table_name, column_name FROM information_schema.columns
    WHERE table_schema = 'public' AND data_type IN ('text', 'character varying', 'jsonb', 'json')
      AND table_name NOT IN ('doc_articles', 'doc_categories')
  LOOP
    EXECUTE format(
      $q$SELECT count(*) FROM %I WHERE regexp_replace(%I::text, '[A-Za-z0-9._%%+-]+@([A-Za-z0-9-]+\.)*(platzeo\.de|staging\.example|platzeo\.invalid)', '', 'g') ~ '[A-Za-z0-9._%%+-]+@[A-Za-z0-9-]+\.[A-Za-z]{2,}'$q$,
      c.table_name, c.column_name) INTO n;
    IF n > 0 THEN bad := bad || format(' %s.%s (%s)', c.table_name, c.column_name, n); END IF;
  END LOOP;
  IF bad <> '' THEN RAISE EXCEPTION 'mail addresses are left in:%', bad; END IF;
END $$;

COMMIT;
