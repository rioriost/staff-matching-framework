BEGIN;

CREATE FUNCTION saas_control.align_stamp_audit_sequences()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp SET row_security = off AS $$
DECLARE
    item record;
    seq regclass;
    table_owner name;
    highest_id bigint;
    sequence_last bigint;
    sequence_called boolean;
    sequence_max bigint;
    restart_at numeric;
BEGIN
    FOR item IN SELECT * FROM (VALUES
        ('pii_vault.pii_access_audit_ledger'::regclass, 'audit_id'),
        ('public.pii_audit_ledger'::regclass, 'entry_id')
    ) AS ledgers(relation, id_column) LOOP
        -- Migration 032 locks all copy relations in SHARE mode before the
        -- fresh manifest check and keeps those locks through first activation.
        IF NOT EXISTS (
            SELECT FROM pg_locks WHERE pid = pg_backend_pid() AND locktype = 'relation'
              AND relation = item.relation AND mode = 'ShareLock' AND granted
        ) THEN
            RAISE EXCEPTION 'Stamp audit sequence alignment requires a locked copy relation: %', item.relation
                USING ERRCODE = '55000';
        END IF;
        SELECT pg_get_userbyid(relowner) INTO STRICT table_owner FROM pg_class WHERE oid = item.relation;
        seq := pg_get_serial_sequence(item.relation::text, item.id_column)::regclass;
        IF seq IS NULL THEN
            RAISE EXCEPTION 'Stamp audit sequence is not owned by %.%', item.relation, item.id_column
                USING ERRCODE = '55000';
        END IF;
        -- Reasserting ownership of an owned sequence leaves its counter
        -- unchanged and acquires AccessExclusiveLock in PostgreSQL 17.
        -- Hold it before reading the counter, even against direct nextval/setval.
        EXECUTE format('ALTER SEQUENCE %s OWNER TO %I', seq, table_owner);

        SELECT s.seqmax INTO sequence_max
        FROM pg_sequence s
        JOIN pg_class c ON c.oid = s.seqrelid
        JOIN pg_attribute a ON a.attrelid = item.relation AND a.attname = item.id_column
        JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
        WHERE s.seqrelid = seq AND c.relpersistence = 'p'
          AND s.seqtypid = 'bigint'::regtype AND s.seqincrement = 1 AND s.seqmin = 1
          AND NOT s.seqcycle AND s.seqcache = 1
          AND a.atttypid = 'bigint'::regtype AND a.attnotnull AND NOT a.attisdropped
          AND seq = pg_get_serial_sequence(item.relation::text, item.id_column)::regclass
          AND pg_get_expr(d.adbin, d.adrelid) = format('nextval(%L::regclass)', seq::text);
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Incompatible Stamp audit sequence for %.%', item.relation, item.id_column
                USING ERRCODE = '55000';
        END IF;

        EXECUTE format('SELECT max(%I) FROM %s', item.id_column, item.relation) INTO STRICT highest_id;
        EXECUTE format('SELECT last_value, is_called FROM %s', seq) INTO STRICT sequence_last, sequence_called;
        restart_at := greatest(highest_id::numeric + 1, sequence_last::numeric + sequence_called::integer);
        IF restart_at NOT BETWEEN 1 AND sequence_max THEN
            RAISE EXCEPTION 'Stamp audit sequence exhausted: %', seq USING ERRCODE = '2200H';
        END IF;
        -- RESTART, unlike setval, rolls back if any later activation step fails.
        EXECUTE format('ALTER SEQUENCE %s RESTART WITH %s', seq, restart_at);
    END LOOP;
    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION saas_control.align_stamp_audit_sequences() FROM PUBLIC;
DO $$
BEGIN
    IF EXISTS (
        SELECT FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
        WHERE p.oid = 'saas_control.align_stamp_audit_sequences()'::regprocedure
          AND acl.grantee <> p.proowner
    ) THEN
        RAISE EXCEPTION 'Default ACL exposes private Stamp audit sequence alignment' USING ERRCODE = '55000';
    END IF;
END;
$$;

CREATE TRIGGER align_stamp_audit_sequences
BEFORE UPDATE OF phase ON saas_control.stamp_cutover_plans
FOR EACH ROW
WHEN (OLD.phase = 'target-staged' AND NEW.phase = 'target-active' AND OLD.verify_local_copy)
EXECUTE FUNCTION saas_control.align_stamp_audit_sequences();
ALTER TABLE saas_control.stamp_cutover_plans ENABLE ALWAYS TRIGGER align_stamp_audit_sequences;

COMMIT;
