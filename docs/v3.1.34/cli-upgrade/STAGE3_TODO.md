# Batch 3 — note reminders

- [x] Date-only reminder fields in list/show and due filtering.
- [x] Revision-checked date set/clear without altering content/status.
- [x] Parsing, date validation, revision and rich-content regressions.

Regression coverage includes leap dates, invalid dates, stale revisions, clearing,
completed-note exclusion and unchanged interleaved text/image content. New due
filters require the date-capable Host method; older Hosts receive no new filter.
