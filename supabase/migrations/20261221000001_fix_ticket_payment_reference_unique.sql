-- idx_tickets_payment_reference_unique allowed only ONE ticket row per
-- payment_reference, but multi-quantity purchases legitimately issue several
-- tickets under the same reference. Every qty > 1 purchase failed issuance
-- after payment succeeded (ticket_issue_failed). Replace with a plain index;
-- idempotency is already guarded by the issued-tickets lookup in app code.

drop index if exists idx_tickets_payment_reference_unique;

create index if not exists idx_tickets_payment_reference
  on tickets (payment_reference)
  where payment_reference is not null;
