-- Capture only pre-upgrade runs. A pending report must publish before the
-- idle writer may consume its work item. New runs never enter this queue.
CREATE TABLE device_repair_queue (
    run_id TEXT PRIMARY KEY REFERENCES scan_runs(id) ON DELETE CASCADE,
    volume_id TEXT,
    added_device INTEGER,
    removed_device INTEGER,
    added_through INTEGER NOT NULL DEFAULT 0,
    removed_through INTEGER NOT NULL DEFAULT 0
) STRICT, WITHOUT ROWID;
INSERT INTO device_repair_queue(run_id)
    SELECT id FROM scan_runs WHERE status='succeeded' AND kind='full';

CREATE TABLE device_repair_state (
    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
    removed_pairs INTEGER NOT NULL DEFAULT 0,
    needs_compaction INTEGER NOT NULL DEFAULT 0 CHECK(needs_compaction IN (0,1))
) STRICT;
INSERT INTO device_repair_state(singleton) VALUES(1);
