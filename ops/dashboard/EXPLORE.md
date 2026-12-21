# Explore

The private meal browser at `/dashboard/explore/` reads the existing no-store dashboard feed every minute. Its additive `mealHistory` is a projection of all standing, nonprivate food entries. Assigned local days drive filtering, never the browser’s time zone. No database, arbitrary query endpoint, local storage or external scripts. Never expose the log, notes, capture references or superseded records here.

Trial rows are excluded by default using the dashboard’s tracking start. Date, text, kind, confidence and per-entry nutrient filters intersect before grouping. Week labels are Mondays. Daily averages divide each displayed nutrient by matching dates reporting it, not by all elapsed days. Export follows visible columns and sort order, not the footer. Inspecting a row shows only the selected projection, not the original payload.
