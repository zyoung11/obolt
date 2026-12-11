/*
 * C driver for the obolt C ABI compatibility harness.
 *
 * Exercises one fixed operation sequence and prints one transcript so
 * the harness can diff the output against the Rust and Zig drivers.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "obolt.h"

/* put_slice writes one borrowed slice or the <nil> marker. */
static void put_slice(obolt_slice s) {
	if (s.data == NULL) {
		fputs("<nil>", stdout);
		return;
	}
	fwrite(s.data, 1, s.len, stdout);
}

/* write_cb seeds the users bucket with three keys. */
static int32_t write_cb(obolt_tx *tx, void *user_data) {
	(void)user_data;
	obolt_bucket *b = NULL;
	int32_t e = obolt_tx_create_bucket_if_not_exists(tx, "users", 5, &b);
	if (e) return e;
	e = obolt_bucket_put(b, "greeting", 8, "world", 5);
	if (e) return e;
	e = obolt_bucket_put(b, "answer", 6, "42", 2);
	if (e) return e;
	e = obolt_bucket_put(b, "empty", 5, NULL, 0);
	if (e) return e;
	e = obolt_bucket_put(b, "empty2", 6, "", 0);
	if (e) return e;
	obolt_slice ev = obolt_bucket_get(b, "empty", 5);
	if (ev.data == NULL || ev.len != 0) {
		printf("[-] empty value lost in the write tx\n");
		return 12;
	}
	printf("empty_write: non-NULL len %llu\n", (unsigned long long)ev.len);
	obolt_slice mv = obolt_bucket_get(b, "absent", 6);
	if (mv.data != NULL) {
		printf("[-] absent key returned a value\n");
		return 13;
	}
	return 0;
}

/* read_cb prints two lookups and probes a missing key. */
static int32_t read_cb(obolt_tx *tx, void *user_data) {
	(void)user_data;
	obolt_bucket *b = obolt_tx_bucket(tx, "users", 5);
	if (!b) return 11;
	fputs("get: ", stdout);
	put_slice(obolt_bucket_get(b, "greeting", 8));
	fputs("\n", stdout);
	obolt_slice miss = obolt_bucket_get(b, "missing", 7);
	if (miss.data == NULL) {
		printf("missing: nil\n");
	} else {
		printf("missing: unexpected value\n");
		return 14;
	}
	obolt_slice ev = obolt_bucket_get(b, "empty", 5);
	if (ev.data == NULL || ev.len != 0) {
		printf("[-] empty value lost across transactions\n");
		return 15;
	}
	printf("empty_read: non-NULL len %llu\n", (unsigned long long)ev.len);
	obolt_slice e2 = obolt_bucket_get(b, "empty2", 6);
	if (e2.data == NULL || e2.len != 0) {
		printf("[-] empty2 value lost across transactions\n");
		return 16;
	}
	printf("empty2_read: non-NULL len %llu\n", (unsigned long long)e2.len);
	return 0;
}

/* kv_cb prints one key/value pair from the foreach walk. */
static int32_t kv_cb(obolt_slice key, obolt_slice value, void *user_data) {
	(void)user_data;
	fputs("kv: ", stdout);
	put_slice(key);
	fputs(" = ", stdout);
	put_slice(value);
	fputs("\n", stdout);
	return 0;
}

int main(void) {
	obolt_options opts;
	memset(&opts, 0, sizeof opts);
	opts.no_sync = 1;
	opts.page_size = 4096;

	obolt_db *db = NULL;
	int32_t e = obolt_db_open("ffi_c.db", 0644, &opts, &db);
	if (e) {
		printf("[-] open failed: %s\n", obolt_error_string(e));
		return 1;
	}

	e = obolt_db_update(db, write_cb, NULL);
	printf("update: %d %s\n", e, obolt_error_string(e));

	e = obolt_db_view(db, read_cb, NULL);
	printf("view: %d %s\n", e, obolt_error_string(e));

	obolt_stats st;
	memset(&st, 0, sizeof st);
	obolt_db_stats(db, &st);
	printf("stats: tx_n=%lld pages=%lld\n",
	       (long long)st.tx_n, (long long)st.tx_stats.page_count);

	obolt_info info;
	memset(&info, 0, sizeof info);
	obolt_db_info(db, &info);
	printf("info: page_size=%lld\n", (long long)info.page_size);

	obolt_tx *tx = NULL;
	e = obolt_db_begin(db, 1, &tx);
	if (e) {
		printf("[-] begin failed: %s\n", obolt_error_string(e));
		return 1;
	}
	obolt_bucket *b = obolt_tx_bucket(tx, "users", 5);
	if (!b) {
		printf("[-] bucket missing\n");
		return 1;
	}

	uint64_t seq = 0;
	e = obolt_bucket_next_sequence(b, &seq);
	printf("seq: %d %llu\n", e, (unsigned long long)seq);

	obolt_cursor *c = NULL;
	e = obolt_bucket_cursor(b, &c);
	if (e) {
		printf("[-] cursor failed: %s\n", obolt_error_string(e));
		return 1;
	}
	for (obolt_kv kv = obolt_cursor_first(c); kv.key.data;
	     kv = obolt_cursor_next(c)) {
		fputs("cursor: ", stdout);
		put_slice(kv.key);
		fputs(" = ", stdout);
		put_slice(kv.value);
		fputs("\n", stdout);
	}
	obolt_kv hit = obolt_cursor_seek(c, "greeting", 8);
	fputs("seek: ", stdout);
	put_slice(hit.key);
	fputs(" = ", stdout);
	put_slice(hit.value);
	fputs("\n", stdout);
	e = obolt_cursor_delete(c);
	printf("cursor_delete: %d %s\n", e, obolt_error_string(e));
	obolt_cursor_close(c);

	e = obolt_bucket_for_each(b, kv_cb, NULL);
	printf("foreach: %d %s\n", e, obolt_error_string(e));

	obolt_bucket *sb = NULL;
	e = obolt_bucket_create(b, "sub", 3, &sb);
	printf("sub_create: %d %s\n", e, obolt_error_string(e));

	e = obolt_tx_commit(tx);
	printf("commit: %d %s\n", e, obolt_error_string(e));

	e = obolt_db_begin(db, 0, &tx);
	b = obolt_tx_bucket(tx, "users", 5);
	fputs("after delete: ", stdout);
	put_slice(obolt_bucket_get(b, "greeting", 8));
	fputs("\n", stdout);
	fputs("answer kept: ", stdout);
	put_slice(obolt_bucket_get(b, "answer", 6));
	fputs("\n", stdout);
	obolt_tx_rollback(tx);

	e = obolt_db_begin(db, 1, &tx);
	b = obolt_tx_bucket(tx, "users", 5);
	int32_t e2 = obolt_bucket_delete(b, "answer", 6);
	printf("bucket_delete: %d %s\n", e2, obolt_error_string(e2));
	e2 = obolt_bucket_delete_bucket(b, "sub", 3);
	printf("bucket_delete_bucket: %d %s\n", e2, obolt_error_string(e2));
	obolt_tx_rollback(tx);

	obolt_db *db2 = NULL;
	e = obolt_db_open("ffi_c_dst.db", 0644, NULL, &db2);
	if (e) {
		printf("[-] open2 failed: %s\n", obolt_error_string(e));
		return 1;
	}
	e = obolt_compact(db2, db, 0);
	printf("compact: %d %s\n", e, obolt_error_string(e));

	e = obolt_db_close(db2);
	printf("close2: %d %s\n", e, obolt_error_string(e));
	e = obolt_db_close(db);
	printf("close: %d %s\n", e, obolt_error_string(e));

	obolt_db *missing = NULL;
	e = obolt_db_open("obolt_absent_dir/ffi_c.db", 0644, NULL, &missing);
	printf("open_missing: %d %s\n", e, obolt_error_string(e));
	if (e != OBOLT_FILE_NOT_FOUND) {
		printf("[-] missing file reported %d, want %d\n", e, OBOLT_FILE_NOT_FOUND);
		return 14;
	}

	e = obolt_tx_commit(tx);
	printf("commit_after_rollback: %d %s\n", e, obolt_error_string(e));
	if (e != OBOLT_TX_CLOSED) {
		printf("[-] second commit reported %d, want %d\n", e, OBOLT_TX_CLOSED);
		return 15;
	}

	remove("ffi_c.db");
	remove("ffi_c_dst.db");
	return 0;
}
