-- =====================================================================
-- 02_seed_example_cwru_universal.sql
-- Example data: CWRU "Universal" meal plan, Periods 2-6 (mobile-order venues).
-- Period 1 (dining commons) is left out on purpose: it has no mobile ordering.
-- Safe to re-run. To use this for another school or plan, copy the file and
-- change the names and limits. A NULL limit means "no limit".
--
-- Hours are NOT included yet. A location with no hours is treated as always
-- open. Add rows to mealswipe.location_hours (see bottom) when you have them.
-- =====================================================================

insert into mealswipe.categories (slug, name, daily_limit, weekly_limit, sort_order) values
  ('grab-and-go', 'Grab & Go',  3, 14, 1),
  ('late-night',  'Late Night', 2,  7, 2),
  ('convenience', 'Convenience',4, 15, 3),
  ('portable',    'Portable',   2,  7, 4),
  ('scholar',     'Scholar',    2,  2, 5)
on conflict (slug) do update
  set name = excluded.name, daily_limit = excluded.daily_limit,
      weekly_limit = excluded.weekly_limit, sort_order = excluded.sort_order;

insert into mealswipe.locations (category_id, name, sort_order)
select c.id, v.name, v.ord
from (values
  ('grab-and-go', 'Elephant Step-Inn',     1),
  ('grab-and-go', 'HEC Press & Bakery',    2),
  ('grab-and-go', 'Dunkin'' Donuts @ TVUC',3),
  ('grab-and-go', 'BRB Starbucks',         4),
  ('grab-and-go', 'PBL Café',              5),
  ('grab-and-go', 'KSL Bag-it',            6),
  ('grab-and-go', 'Near and Far',          7),
  ('grab-and-go', 'Roast and Pour',        8),

  ('late-night',  'The Den',               1),
  ('late-night',  'Knight Bytes',          2),
  ('late-night',  'Carlton Hot Honey',     3),
  ('late-night',  'Fribley Late Night',    4),

  ('convenience', 'BRB Café',              1),
  ('convenience', 'HEC Café',              2),
  ('convenience', 'SpartieMart/Fujisan',   3),

  ('portable',    'Med23',                 1),
  ('portable',    'PK @ CWRU',             2),
  ('portable',    'Choolaah',              3),
  ('portable',    'Cle Table',             4),
  ('portable',    'Ramen Bar',             5),
  ('portable',    'Subway',                6),
  ('portable',    'Local Taco',            7),
  ('portable',    'Tomlinson Cafe',        8),   -- new; category unconfirmed

  ('scholar',     'Jolly Scholar',         1),
  ('scholar',     'Jolly''s Pizza',        2),
  ('scholar',     'SouthSide Scholar',     3),
  ('scholar',     'Road Scholar',          4)
) as v(slug, name, ord)
join mealswipe.categories c on c.slug = v.slug
on conflict (category_id, name) do nothing;

-- ---------------------------------------------------------------------
-- Opening hours example (commented out). dow: 0=Sun, 1=Mon ... 6=Sat.
-- Local time. closes <= opens means it runs past midnight; '24:00' = midnight.
--
-- insert into mealswipe.location_hours (location_id, dow, opens, closes)
-- select l.id, d, '11:00', '21:00'
-- from mealswipe.locations l, generate_series(1, 5) d      -- Mon-Fri
-- where l.name = 'Subway';
-- ---------------------------------------------------------------------
