# Setting up your own MealShare

MealShare is a free website you run yourself. Friends see how many meal-plan swipes you have left and send you requests. You approve them from a password-protected host page and get a phone notification for each one.

It costs nothing to run. You need three free accounts, and no coding.

| Service | What it does |
|---|---|
| [Supabase](https://supabase.com) | The database. It stores swipes, requests and settings, and enforces every rule. |
| [Netlify](https://www.netlify.com) | Hosts the four website files. |
| [ntfy](https://ntfy.sh) | Sends push notifications to your phone and computer. No account needed. |

> **Check your school's rules first.** Many meal plans say meals are for the plan holder only. Whether and how you use this is up to you.

Setup takes about 30 minutes.

---

## 1. Create the database (Supabase)

1. Sign up at supabase.com and click **New project**. Pick any name. Save the database password somewhere safe; MealShare itself never uses it.
2. When the project is ready, open **SQL Editor** and click **New query**.
3. Run each of these files in order. Open the file, copy all of it, paste it into the editor, and press **Run**:

   | File | What it does |
   |---|---|
   | `sql/01_schema.sql` | Creates everything. Safe to re-run; running a newer version upgrades you and keeps your data. |
   | `sql/02_seed_example_cwru_universal.sql` | Example categories and locations (CWRU's Universal plan). **Edit it for your school first**; see section 6. |
   | `sql/03_set_admin_password.sql` | Replace the placeholder with your own admin password (8+ characters) before running. Then clear the editor, and never commit your real password. |
   | `sql/04_menus.sql` | Optional. Example menus and opening hours (CWRU). Skip it, or make your own; see section 7. |

4. Optional check: run `sql/tests/smoke_test.sql`. It shows a red error reading **"TEST RESULT: 93 passed, 0 failed"**. The error is on purpose: it undoes everything the test did, so your data is untouched.

If `01_schema.sql` shows a notice about **pg_net**, turn it on under **Database → Extensions**. Notifications need it.

## 2. Connect the website to your database

1. In Supabase, open **Project Settings → API** and copy the **Project URL** and the **publishable (anon) key**.
2. Copy `config.example.js` to a new file named `config.js` and paste both values in.

Both values are designed to be public. Friends can only do what the database functions allow, and every host action requires your password.

## 3. Put it online (Netlify)

1. Make a folder containing only `index.html`, `admin.html`, `style.css` and `config.js`.
2. Go to **app.netlify.com/drop** and drag that folder onto the page.
3. Rename the site under **Site configuration → General → Site details → Change site name**, for example `mealshare-yourschool`.
4. Open `https://YOUR-SITE.netlify.app` for the public page, and `/admin.html` for the host page.

To update the site later, drag the folder onto your site's **Deploys** tab again. The address stays the same.

## 4. Set up the host page

Open `/admin.html`, unlock it, then open **Settings and notifications**:

- Click **Use the address I'm on now**, so tapping a notification opens the host page.
- Set **Guest swipes counted from** to your semester's first day, and the number of guest swipes your plan has.
- Adjust the **cooldown** to match how long your ordering app makes you wait between orders. Test it; the official number is often wrong.
- Press **Save settings**.

## 5. Notifications (ntfy)

Your notification topic is shown under **Settings and notifications**. Anyone who knows it can read your notifications, so keep it private.

- **Phone:** install the ntfy app (Android or iOS) and subscribe to that topic. On Android, set the app's battery usage to *unrestricted* so alerts arrive while the phone is locked.
- **Computer:** open `https://ntfy.sh/YOUR-TOPIC` in Chrome or Edge and allow notifications.
- Press **Send test notification** to check.

## 6. Adapting it to your school

Copy `sql/02_seed_example_cwru_universal.sql` and edit two lists:

- **Categories:** one row per swipe category, with its daily and weekly limits. Write `null` for "no limit".
- **Locations:** each place you can order from, with the category it belongs to.

These go in the `mealswipe.config` table. Edit it in **Table Editor**: switch the schema dropdown to `mealswipe`.

| Setting | Meaning |
|---|---|
| `timezone` | Your school's timezone, for example `America/Chicago` |
| `week_start_dow` | The day your plan's week resets: 0 = Sunday … 6 = Saturday |
| `reset_offset_minutes` | Minutes after midnight when limits reset; 1 means 12:01 AM |

Locations with no opening hours are treated as always open. Mark one closed any time from the host page.

## 7. Menus and opening hours (optional)

Menus let friends pick items and options instead of typing a note. Write them as JSON, using `menus/cwru_menus.json` as the example; the format is described at the top of `tools/menus_to_sql.py`. Then convert them:

```
python3 tools/menus_to_sql.py menus/your_menus.json > sql/04_menus.sql
```

Run the result in the SQL Editor. Its last table lists any JSON location that didn't match a database location by name. Re-running it is safe, and "sold out" marks you set on the host page survive re-imports.

Opening hours go in each location's `hours` text, for example `"Mon–Thurs, 10am–5pm and Fri, 10am–3pm"`, or `"Closed from Dec 18th to Jan 3rd."`.

## 8. Day to day

- **Approve or deny** requests on the host page. Approving starts the cooldown and counts the swipe.
- **Log a swipe** for orders you place yourself, so the counts stay right. Use **Undo** in the activity log for mistakes.
- **Attach receipt** under *Recent orders*. Only the friend who ordered can see it, and it deletes itself after 24 hours.
- **Mark items sold out**, switch a location **Off**, or **Close to new orders** when you're unavailable.
- **Guest swipes:** friends can ask to join you. Accepting logs one guest swipe.

The free Supabase tier pauses a project after about a week with no use. Click **Restore** in the dashboard when you come back. Your data is kept.

## Troubleshooting

- **"Can't reach the server"**: check `config.js`, and whether the Supabase project is paused.
- **The admin page won't unlock**: re-run `sql/03_set_admin_password.sql` with a new password. Five wrong tries lock logins for 10 minutes.
- **No notifications**: look for an error under *Settings and notifications* (the last send error is shown there), check that pg_net is enabled, and check the ntfy topic.
