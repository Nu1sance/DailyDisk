-- The original published payload stays immutable. A null ranking here
-- means the verified ranking already lives in daily_reports.payload_json.
CREATE TABLE report_detail_state (
    run_id TEXT NOT NULL,
    storage_domain_id TEXT NOT NULL,
    ranking_json BLOB,
    summary_digest BLOB NOT NULL CHECK(length(summary_digest) = 32),
    expired_after_days INTEGER CHECK(expired_after_days IN (7,14,30,90,180)),
    PRIMARY KEY (run_id, storage_domain_id),
    FOREIGN KEY (run_id, storage_domain_id)
        REFERENCES daily_reports(run_id, storage_domain_id) ON DELETE CASCADE
) STRICT, WITHOUT ROWID;
