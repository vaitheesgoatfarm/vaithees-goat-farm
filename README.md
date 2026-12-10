# Goat Farm Manager — Online Starter

This package is a starting point for a bilingual (English/Tamil) responsive web app backed by Supabase PostgreSQL. It is **not yet deployed**; you must create the hosted project and configure the credentials.

## Files
- `index.html` — default entry point for the Supabase-backed app; add `?local=1` to open the browser-only prototype
- `cloud.html` — responsive sign-in and cloud records interface
- `app.js` — Supabase client and CRUD screens
- `schema.sql` — database tables, constraints, and Row Level Security (RLS)
- `manifest.json` — installable web app metadata

## Part A — Create Supabase database
1. Open https://supabase.com/ and create an account/project.
2. In Project Settings > API, copy the Project URL and the publishable key (or anon key).
3. Open SQL Editor > New query. Paste all of `schema.sql`, then Run.
4. Open another SQL Editor query, paste `20261020_vaccination_module.sql`, and Run it after `schema.sql`.
   - This migration is repeatable and repairs missing goat purchase/sale and vaccination columns.
5. Open another SQL Editor query, paste `20261210_inventory_costs.sql`, and Run it to add inventory total-cost and delivery-charge columns.
6. In Authentication > Providers, ensure Email is enabled.
7. In Authentication settings, set the Site URL to the website URL after deploying. During testing, use the Supabase preview/deployment URL as appropriate.

## Part B — Create the first farm
1. Sign up using the app once after configuring the Supabase keys in `app.js`.
2. In Supabase Dashboard > Authentication > Users, copy your user UUID.
3. In Table Editor, open `farms` and insert a row with `name` = your farm name and `created_by` = your user UUID. Save and copy the new farm `id`.
4. In Table Editor, open `farm_members` and insert `farm_id` = the new farm UUID, `user_id` = your user UUID, `role` = `owner`.
5. Sign out and sign in again in the app, then refresh.

## Part C — Configure the app
Edit `app.js` and replace:
- `PASTE_YOUR_SUPABASE_PROJECT_URL_HERE`
- `PASTE_YOUR_SUPABASE_PUBLISHABLE_OR_ANON_KEY_HERE`

Use only the project URL and publishable/anon key in the browser. **Never use the service_role key in frontend code.**

## Part D — Deploy the website
Simple option: Vercel static deployment.
1. Create a Vercel account at https://vercel.com/.
2. Create a GitHub repository and upload the contents of this folder, or import the repository into Vercel.
3. Deploy as a static site (no build command; output/root directory is the project folder).
4. In Supabase Authentication URL configuration, set Site URL to the Vercel deployment URL.
5. Open the Vercel URL on your computer and phone, sign in using the same account, and test creating a goat record from each device.

You can also use another static host that serves HTML/JS files over HTTPS.

## Prisma ORM configuration
- Prisma is initialized with PostgreSQL settings in `prisma/schema.prisma` and `prisma7.config.ts`.
- Set `DATABASE_URL` to the Supavisor transaction-pooler URL and `DIRECT_URL` to the session-pooler URL in `.env.local`. Replace `[YOUR-PASSWORD]` locally, percent-encoding any special characters. Do not commit the file or expose these database credentials in browser code.
- Run `npx prisma validate` to check the configuration. Run `npx prisma db pull` only after adding a valid database password to introspect the existing database.
- The current schema is managed by `schema.sql` and `migrations/`; introspect before using Prisma migrations so existing Row Level Security policies and database-specific SQL are preserved.

## Included in this starter
- Email/password sign-in and sign-up via Supabase Auth
- Shared online records for goat registration, health/vaccination, breeding, birth events, mortality, transactions, inventory and finance entries
- English/Tamil interface labels and responsive phone/desktop layout
- PostgreSQL constraints and RLS policies based on farm membership
- Basic dashboard counts
- Health records support multiple medicines for one goat and date: add one medicine row per injection, tablet, syrup, etc., with its own dose, batch, expiry, and cost.
- Vaccination schedules, individual dose history, upcoming/overdue views, batch inventory, audit overrides, and CSV/print reports

## Vaccination setup and clinical safety
- The migration adds inactive, blank templates for PPR, FMD, ET, HS, Goat Pox, Anthrax, and ORF. It intentionally does not set ages, dose amounts, routes, intervals, or campaign months.
- A farm owner or manager must enter a product-specific protocol, cite its source, record its review date, and mark veterinarian confirmation before activating a schedule. Anthrax and ORF should only be activated when the local veterinarian indicates them.
- The database rejects incomplete active schedules and records doses only through an atomic RPC that checks farm membership, schedule, goat age, dose sequence, and selected stock batch. Interrupted primary courses require veterinarian review.
- Medicine reminders can be sent through WhatsApp after configuring the WhatsApp Business sender and scheduled Supabase function; follow the setup below. Other reminders remain in-app only.
- Use current written guidance from your veterinarian, TANUVAS/IVRI/ICAR, the local veterinary department, and the exact product label. The official portals are [TANUVAS](https://www.tanuvas.ac.in/) and [DAHD India](https://dahd.gov.in/); verify the applicable protocol with your local veterinary department before entering or activating values.
- After the migration is applied, reload the app and open Vaccination > Schedule settings. Create or edit a template, complete the reviewed product/protocol fields, and activate it only after veterinary confirmation.

## Set up automatic WhatsApp medicine reminders
The reminder service sends a WhatsApp template message at 9:00 AM Asia/Kolkata, three days before and on the `next_due_date` in a health record. It sends once per health record, due date, and reminder stage. Delivery requires a Meta WhatsApp Business sender, an approved message template, and a scheduled Supabase Edge Function; adding the code alone does not activate WhatsApp delivery.

1. Apply `20261203_whatsapp_medicine_reminders.sql` in the same Supabase project, after `schema.sql` and `20261020_vaccination_module.sql`.
2. In Meta WhatsApp Manager, create and approve a utility template named `medicine_due_reminder` with five body placeholders, for example: `Medicine reminder: Goat {{1}} is due for {{2}} (dose: {{3}}) on {{4}}. Reminder: {{5}}. Follow your veterinarian's instructions.` Note the exact approved language code.
3. Install/use the Supabase CLI, log in, link it to this project, and deploy the function. JWT verification is disabled for this function because it validates its own `x-cron-secret` header:

   ```text
   supabase login
   supabase link --project-ref <project-ref>
   supabase functions deploy medicine-whatsapp-reminders --no-verify-jwt
   ```

   In Supabase Dashboard > Edge Functions > Secrets, set these values. Get the phone-number ID and access token from Meta, and use the exact current Graph API version and template language from your Meta setup:

   ```text
   MEDICINE_REMINDER_CRON_SECRET=<long random secret>
   WHATSAPP_PHONE_NUMBER_ID=<Meta phone number ID>
   WHATSAPP_ACCESS_TOKEN=<Meta access token>
   WHATSAPP_TEMPLATE_NAME=medicine_due_reminder
   WHATSAPP_TEMPLATE_LANGUAGE=<approved template language code>
   WHATSAPP_GRAPH_API_VERSION=<supported Graph API version>
   ```

   Supabase provides `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY` to Edge Functions. Keep all sender credentials and the cron secret server-side; never add them to `app.js`, the website, or source control. The `verify_jwt = false` setting is safe only while the function's cron-secret check is enabled.
4. Enable Supabase `pg_cron`, `pg_net`, and Vault extensions. Store the function URL and the same random cron secret in Vault (run once, replacing placeholders):

   ```sql
   select vault.create_secret(
     'https://<project-ref>.supabase.co/functions/v1/medicine-whatsapp-reminders',
     'medicine_reminder_function_url'
   );
   select vault.create_secret('<same long random secret>', 'medicine_reminder_cron_secret');
   ```

   Schedule the function daily at 03:30 UTC (09:00 India time):

   ```sql
   select cron.schedule(
     'medicine-whatsapp-reminders',
     '30 3 * * *',
     $job$
       select net.http_post(
         url := (select decrypted_secret from vault.decrypted_secrets where name = 'medicine_reminder_function_url'),
         headers := jsonb_build_object(
           'Content-Type', 'application/json',
           'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'medicine_reminder_cron_secret')
         ),
         body := '{}'::jsonb
       );
     $job$
   );
   ```
5. In the app dashboard, have an owner/manager enter the recipient's WhatsApp number in E.164 format (for example `+919876543210`), confirm the recipient opted in, and enable reminders. Add or update health records with the correct `next_due_date`. Test with a consenting recipient before relying on delivery.

Review scheduled invocations and the `medicine_reminder_deliveries` table for errors. A failed delivery can be retried by invoking the function again on that reminder date; delivery failures are logged for investigation. The service sends due-date reminders, not medication instructions; follow the veterinarian's directions.

## Important limitations before production use
- This is an initial starter, not a fully audited production application.
- It does not yet include automated database backup configuration, general audit-log UI, file/photo uploads, push notifications, offline queue, or complete goat-to-goat foreign-key linking. WhatsApp reminders require the separate Meta and Supabase setup above. Vaccination has its own due-date override audit and atomic stock usage, but those do not replace a full farm audit system.
- Birth events do not automatically create individual kid records; register each kid in the goat register.
- Purchase/sale entries do not yet update individual goat status automatically.
- Use a veterinarian-approved vaccination, deworming and treatment plan.
- For a commercial herd of 200+ goats, test security, restore from backups, and validate all workflows before relying on this system for business-critical records.

## Deploy the vaccination update
1. In the Supabase project configured in `app.js`, apply `20261020_vaccination_module.sql` in SQL Editor after `schema.sql` has been installed.
2. In Supabase Table Editor or the app, have an owner/manager verify and activate each vaccine schedule; all templates begin inactive and contain no clinical defaults.
3. Deploy the updated project root to Vercel as a static site. No build command is required.
4. In the deployed app, verify sign-in, the Vaccination dashboard, a schedule approval, one test dose using a test batch, exports, and access with owner/manager/staff/viewer roles before using real records.

If Vaccination shows that its tables are missing, rerun the latest `20261020_vaccination_module.sql` in the same Supabase project used by the app, confirm SQL Editor completes without errors, then reload the page. The schema-cache reload is at the end of the script. If it reports that no farm membership exists, add the signed-in user to `farm_members` for the farm before retrying.

