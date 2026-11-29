-- ============================================================================
-- FORTFOLIO 2.0 - PHASE 2.2 (part 1 of 2): NEW LEDGER TRANSACTION TYPES
-- Apply AFTER 03 and BEFORE 05, as its OWN migration/transaction:
-- PostgreSQL cannot use a newly added enum value in the same transaction
-- that added it, and 05 references these values.
-- ============================================================================
-- RECONCILIATION   (spec §7, decision D1): aligns ledger cash to the broker.
-- OPENING_POSITION (spec §7, decision D2): imports a holding bought before
--                  logging (units + broker average cost + original date).
alter type transaction_type add value if not exists 'RECONCILIATION';
alter type transaction_type add value if not exists 'OPENING_POSITION';
