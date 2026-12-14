-- Offline repair for the audited 3.1.4 database. Back up first, drain every source
-- spool and stop writers. Run only on a complete restore or during deployment.
-- Never infer a different tenant, project, path or replacement from these rows.
BEGIN TRANSACTION;

LET $sources = SELECT VALUE id FROM (
  SELECT id, path, project_key, source_turn_link_state,
    type::record('session_turn', source_turn_id).{ id, path, project_key } AS turn
  FROM semiote WHERE source_turn_id != NONE
    AND source_turn_link_state IN ['linked', 'legacy', 'pending']
) WHERE (source_turn_link_state = 'pending' AND turn.id = NONE)
   OR (source_turn_link_state IN ['linked', 'legacy'] AND turn.id != NONE AND (
        (turn.path != NONE AND path != turn.path)
        OR (project_key != NONE AND project_key != turn.project_key)
   ));

LET $evidence = SELECT VALUE id FROM (
  SELECT id, user_id,
    type::record('semiote', fact_id).{ id, user_id, project_key, path } AS fact,
    type::record('session_turn', turn_id).{ id, user_id, project_key, path } AS turn
  FROM source_turn_evidence WHERE link_state = 'linked'
) WHERE fact.id != NONE AND turn.id != NONE
    AND user_id = fact.user_id AND user_id = turn.user_id AND (
      (turn.path != NONE AND fact.path != turn.path)
      OR (fact.project_key != NONE AND fact.project_key != turn.project_key)
    );

LET $edges = SELECT VALUE id FROM entity_edges
  WHERE kind = 'mentioned_in' AND record::tb(out) = 'semiote' AND !record::exists(out);

-- A historic consolidation writer wrapped an already formatted record ID twice.
LET $cycles = SELECT VALUE id FROM semiote
  WHERE active = false AND inactive_reason = 'superseded'
    AND superseded_by = payload.supersededById
    AND superseded_by = string::concat('semiote:⟨semiote:⟨', <string>record::id(id), '\\⟩⟩');

UPDATE $sources SET source_turn_link_state = 'unavailable' RETURN NONE;
UPDATE $evidence SET link_state = 'unavailable' RETURN NONE;
DELETE $edges RETURN NONE;
UPDATE $cycles SET superseded_by = NONE, payload.supersededById = NONE RETURN NONE;
RETURN { unavailable: array::len($sources), evidence: array::len($evidence), orphanEdges: array::len($edges), selfReferences: array::len($cycles) };
COMMIT TRANSACTION;
