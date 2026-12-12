# Fuente dashboards

Grafana dashboards that read a Fuente server's PostgreSQL database directly.
They need Grafana 11 or later with the built-in PostgreSQL data source.

| Dashboard | What it shows |
| --- | --- |
| `heart.json` | Resting, walking and variability trends; cardio fitness; daily heart rate; AFib burden; heart alerts; every ECG, with a waveform viewer |
| `sleep.json` | Sleep stages and time asleep each night; bedtime and wake time; breathing rate, blood oxygen and breathing disturbances while asleep; wrist temperature; sleeping heart rate; sleep apnea notifications |
| `body.json` | Weight, BMI, body fat and lean mass with 30-day averages; blood pressure with its category per reading and hypertension notifications; blood glucose, time in range and meal tags |

## 1. Create a read-only database login

Grafana only ever reads, so give it a login that can't change anything. Run this
as the database owner, choosing your own password:

```sql
CREATE ROLE fuente_grafana LOGIN PASSWORD 'choose-a-password';
GRANT CONNECT ON DATABASE fuente TO fuente_grafana;  -- your database's name
GRANT USAGE ON SCHEMA public TO fuente_grafana;
GRANT SELECT ON TABLE public.health_records TO fuente_grafana;
ALTER ROLE fuente_grafana SET default_transaction_read_only = on;
ALTER ROLE fuente_grafana SET statement_timeout = '60s';
```

The dashboards only read `health_records`, so that's the only table the login
can see. Having no write grants is what keeps it read-only; the read-only
default is a backstop against mistakes, not a security boundary, because a
session can turn it off. The statement timeout stops a runaway query from
loading the database for long.

Anyone who can use the data source in Grafana can query that table, so only
give access to people you'd show your health data to.

## 2a. Use your own Grafana

1. **Add a data source:** Connections → Data sources → Add → PostgreSQL. Use
   the database's host, port, name, the `fuente_grafana` login, and TLS mode
   `require` for a hosted database such as Render's.
2. **Import the dashboards:** Dashboards → New → Import and upload each file in
   `grafana/dashboards/`.
3. **Pick the data source** in the **Data source** menu at the top of each
   dashboard, then save. It starts on your default data source, so you can
   skip this if that's the Fuente one.

Or script steps 2 and 3 with `import.sh`, which needs `curl` and `jq`. Create
a service account with the Editor role (Administration → Users and access →
Service accounts) and give the script one of its tokens:

```sh
cd dashboards
GRAFANA_URL=https://grafana.example.com \
GRAFANA_TOKEN=glsa_... \
GRAFANA_DATASOURCE_UID=... \
./import.sh
```

- `GRAFANA_DATASOURCE_UID` is optional and picks the Fuente data source. It's
  the last part of the data source's URL in Grafana. Without it, the
  dashboards start on your default data source.
- `GRAFANA_FOLDER_UID` is optional and puts the dashboards in that folder.
  Without it, dashboards you already imported stay in their folder.
- Running the script again updates the dashboards in place, so it's how you
  pick up new versions. It also replaces any edits you saved in Grafana.

## 2b. Or run Grafana on this computer

You need Docker.

```sh
cd dashboards
cp .env.example .env   # then fill in the database details
docker compose up -d
```

Open <http://localhost:3000>. The heart dashboard is the home page. This
Grafana has no login and only listens on this computer, so don't expose port
3000 to a network. Edits made in the browser are kept until you restart it;
to keep one, export the dashboard's JSON over its file in `grafana/dashboards/`.

## Notes on the data

- **Times are UTC.** The dashboards show UTC, and the heart dashboard's daily
  figures use UTC days, so both agree. Change it with the time zone setting in the time picker.
- **Chest straps don't outweigh the Watch.** Some heart rate sources record
  every second. Daily heart rate averages each minute first, so each source
  counts once per minute.
- **A night is named by the morning it ends.** Sleep that starts between noon
  one day and noon the next counts toward the next day, in the time zone it was
  recorded in. Bedtimes and wake times are local times, not UTC.
- **Sleep stages come first.** Asleep and stage records from every app are
  merged, so a second sleep app's records add to the Watch's rather than
  replacing them. Nights with no asleep record, usually older ones, fall back
  to time in bed from the iPhone or the Clock app, shown in grey.
- **AFib burden of 2% means "2% or less".** Apple reports every week at or
  below 2% as 2%.
- **ECGs** are drawn from the voltages the app sends, in three 10-second
  strips. Pick one in the **ECG** menu or click a row in the ECG table.
- **Units are menus.** Weight starts in pounds; pick kilograms in the
  **Weight** menu. Pick mg/dL or mmol/L in the **Glucose** menu.
- **Blood pressure categories** follow the 2017 ACC/AHA guideline, and each
  reading takes the higher of its systolic and diastolic categories.
