# Extract job and metric data from Galaxy's database.

from datetime import datetime, timezone
import csv
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

FORMAT_VERSION = 1
COLUMNS = {
	'jobs': ['job_id', 'create_time', 'update_time', 'state_raw', 'tool_id_raw', 'tool_version', 'galaxy_version', 'destination_id', 'handler', 'runner_name', 'user_id', 'exit_code', 'copied_from_job_id', 'imported', 'dynamic_tool_id', 'dynamic_tool_format'],
	'numeric_metrics': ['metric_id', 'job_id', 'plugin', 'metric_name', 'metric_value_raw'],
	'job_states': ['state_history_id', 'job_id', 'create_time', 'state_raw'],
	'failure_evidence': ['job_id', 'evidence_source', 'evidence_index', 'code_raw', 'exit_code', 'severity_raw', 'limit_value_raw', 'limit_unit_raw', 'enforcement_status', 'evidence_status'],
	'users': ['user_id', 'create_time', 'update_time', 'deleted', 'purged', 'active'],
	'user_activity': ['user_id', 'activity_date', 'imported', 'job_count'],
	'job_datasets': ['association_type', 'association_id', 'job_id', 'direction', 'role_raw', 'dataset_instance_type', 'dataset_instance_id', 'dataset_id', 'dataset_version', 'resolution_status'],
	'dataset_features': ['dataset_instance_type', 'dataset_instance_id', 'dataset_id', 'requested_version', 'observed_version', 'version_status', 'extension', 'dbkey_values_json', 'dbkey_status', 'file_size', 'total_size', 'dataset_state', 'dataset_deleted', 'dataset_purged', 'metadata_encoding', 'metadata_status', 'source_update_time', 'job_time_correspondence'],
	'dataset_numeric_features': ['dataset_instance_type', 'dataset_instance_id', 'requested_version', 'observed_version', 'version_status', 'feature_name', 'value_raw', 'unit', 'value_status'],
	'storage': ['observation_time', 'known_bytes', 'included_dataset_count', 'unknown_size_count', 'fallback_size_count', 'scope_exception_count', 'definition_version'],
}
SCHEMA_VERSIONS = {'jobs': 2}
ENTITIES = {
	'jobs': {'required': ['jobs'], 'optional': ['numeric_metrics', 'job_states', 'failure_evidence', 'job_datasets', 'dataset_features', 'dataset_numeric_features'], 'default': ['jobs', 'numeric_metrics'], 'table': 'job'},
	'users': {'required': ['users'], 'optional': [], 'default': ['users'], 'table': 'galaxy_user'},
	'job_activity': {'required': ['user_activity'], 'optional': [], 'default': ['user_activity'], 'table': 'job'},
	'storage': {'required': ['storage'], 'optional': [], 'default': ['storage'], 'table': 'dataset'},
}
MESSAGE_TYPES = ['regex', 'exit_code', 'max_discovered_files', 'output_collection_security', 'output_discovery', 'stdio_read_error', 'unknown_datatype', 'runtime_environment_warning']
ACTIVITY_CHUNK = 50000
NUMERIC_METADATA = ['sequences', 'reads', 'data_lines', 'columns']
JSON_COMPONENTS = ['failure_evidence', 'dataset_features', 'dataset_numeric_features']
STORAGE_DEFINITION = 'dataset-storage-v1'
STORAGE_STATES = ['new', 'upload', 'queued', 'running', 'ok', 'empty', 'error', 'paused', 'setting_metadata', 'failed_metadata']
ALLOWLIST = [
	['core', 'runtime_seconds'],
	['core', 'galaxy_slots'],
	['core', 'galaxy_memory_mb'],
	['core', 'start_epoch'],
	['core', 'end_epoch'],
	['core', 'resubmission_count'],
	['cgroup', 'cpuacct.usage'],
	['cgroup', 'cpu.stat.usage_usec'],
	['cgroup', 'cpu.stat.user_usec'],
	['cgroup', 'cpu.stat.system_usec'],
	['cgroup', 'memory.max_usage_in_bytes'],
	['cgroup', 'memory.peak'],
	['cgroup', 'memory.memsw.max_usage_in_bytes'],
	['cgroup', 'memory.limit_in_bytes'],
	['cgroup', 'memory.memsw.limit_in_bytes'],
	['cgroup', 'memory.max'],
	['cgroup', 'memory.failcnt'],
	['cgroup', 'memory.events.oom'],
	['cgroup', 'memory.events.oom_kill'],
	['cgroup', 'memory.oom_control.oom_kill'],
	['cgroup', 'memory.oom_control.oom_kill_disable'],
	['cgroup', 'memory.oom_control.under_oom'],
	['cpuinfo', 'processor_count'],
	['meminfo', 'memtotal'],
	['meminfo', 'swaptotal'],
]
DEFAULTS = {'maxRows': 50000, 'maxRangeWidth': 50000, 'maxOutputBytes': 268435456, 'maxRuntimeSeconds': 600, 'statementTimeoutMs': 120000, 'lockTimeoutMs': 3000}
TIMESTAMP = "'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"'"


def encode(value):
	return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def selection_sql(request, alias="j"):
	s = request["selection"]
	if s["entity"] not in ENTITIES:
		raise ValueError("unsupported_selection")
	if s["mode"] == "id_range":
		lo, hi = int(s["lowExclusive"]), int(s["highInclusive"])
		if hi < lo or hi - lo > request["maxRangeWidth"]:
			raise ValueError("unbounded_selection")
		return f"{alias}.id > {lo} AND {alias}.id <= {hi}"
	if s["mode"] == "id_list" and s["entity"] == "jobs":
		ids = [int(x) for x in s["ids"]]
		if not ids or len(ids) > request["maxRows"]:
			raise ValueError("invalid_id_list")
		return f"{alias}.id IN (" + ",".join(map(str, ids)) + ")"
	raise ValueError("unsupported_selection")


def requested_components(request):
	entity = ENTITIES[request["selection"]["entity"]]
	components = request.get("components") or entity["default"]
	if not set(entity["required"]) <= set(components) or not set(components) <= set(entity["required"] + entity["optional"]):
		raise ValueError("unsupported_components")
	return [name for name in entity["required"] + entity["optional"] if name in components]


def activity_chunks(request):
	s = request["selection"]
	lo, hi = int(s["lowExclusive"]), int(s["highInclusive"])
	return [(start, min(start + ACTIVITY_CHUNK, hi)) for start in range(lo, hi, ACTIVITY_CHUNK)]


def text_or_null(column):
	return f"CASE WHEN position('\\x00'::bytea IN {column})=0 THEN convert_from({column},'LATIN1') END"


def failure_evidence_sql(where):
	types = ",".join(f"'{name}'" for name in MESSAGE_TYPES)
	return ("WITH source AS (SELECT j.id AS job_id," + text_or_null("j.job_messages") + " AS body FROM job j WHERE (" + where + ") AND j.job_messages IS NOT NULL),"
		" parsed AS (SELECT job_id,CASE WHEN body IS NOT NULL AND pg_input_is_valid(body,'jsonb') THEN body::jsonb END AS doc FROM source),"
		" items AS (SELECT p.job_id,e.ordinality-1 AS evidence_index,e.value AS message,'observed' AS parse_status"
		" FROM parsed p CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(p.doc)='array' THEN p.doc ELSE '[]'::jsonb END) WITH ORDINALITY e"
		" UNION ALL SELECT job_id,0,NULL,CASE WHEN doc IS NULL THEN 'invalid_encoding' ELSE 'unsupported_encoding' END FROM parsed WHERE doc IS NULL OR jsonb_typeof(doc)<>'array'),"
		" checked AS (SELECT *,coalesce(jsonb_typeof(message)='object' AND message->>'type' IN (" + types + "),false) AS allowed FROM items)"
		" SELECT job_id,'job_messages' AS evidence_source,evidence_index,"
		"CASE WHEN allowed THEN message->>'type' END AS code_raw,"
		"CASE WHEN allowed AND jsonb_typeof(message->'exit_code')='number' AND message->>'exit_code' ~ '^-?[0-9]{1,18}$' THEN message->>'exit_code' END AS exit_code,"
		"CASE WHEN allowed AND jsonb_typeof(message->'error_level')='number' THEN message->>'error_level' END AS severity_raw,"
		"NULL AS limit_value_raw,NULL AS limit_unit_raw,'unknown' AS enforcement_status,"
		"CASE WHEN parse_status<>'observed' THEN parse_status WHEN allowed THEN 'observed' ELSE 'unsupported_type' END AS evidence_status"
		" FROM checked ORDER BY job_id,evidence_index")


def dataset_links_sql(where):
	branches = [
		("job_to_input_dataset", "input", "hda", "dataset_id", "a.dataset_version"),
		("job_to_output_dataset", "output", "hda", "dataset_id", "NULL::integer"),
		("job_to_input_library_dataset", "input", "ldda", "ldda_id", "NULL::integer"),
		("job_to_output_library_dataset", "output", "ldda", "ldda_id", "NULL::integer"),
	]
	return "links AS (" + " UNION ALL ".join(
		f"SELECT '{table}' AS association_type,a.id AS association_id,a.job_id,'{direction}' AS direction,a.name AS role_raw,"
		f"'{kind}' AS dataset_instance_type,a.{column} AS dataset_instance_id,{version} AS dataset_version"
		f" FROM {table} a JOIN job j ON j.id=a.job_id WHERE ({where})"
		for table, direction, kind, column, version in branches) + ")"


def job_datasets_sql(where):
	return ("WITH " + dataset_links_sql(where) +
		" SELECT l.association_type,l.association_id,l.job_id,l.direction,"
		"CASE WHEN l.role_raw ~ '^__new_primary_file_[^|]*[|].*__$' THEN regexp_replace(l.role_raw,'^(__new_primary_file_[^|]*)[|].*__$','\\1__')"
		" WHEN position('|__adapter_part__|' IN l.role_raw)>0 THEN regexp_replace(l.role_raw,'[|]__adapter_part__[|].*$','|__adapter_part__')"
		" ELSE l.role_raw END AS role_raw,l.dataset_instance_type,l.dataset_instance_id,"
		"COALESCE(h.dataset_id,ld.dataset_id) AS dataset_id,l.dataset_version,"
		"CASE WHEN l.dataset_instance_id IS NULL THEN 'not_provided' WHEN COALESCE(h.id,ld.id) IS NULL THEN 'missing_reference' ELSE 'resolved' END AS resolution_status"
		" FROM links l LEFT JOIN history_dataset_association h ON l.dataset_instance_type='hda' AND h.id=l.dataset_instance_id"
		" LEFT JOIN library_dataset_dataset_association ld ON l.dataset_instance_type='ldda' AND ld.id=l.dataset_instance_id"
		" ORDER BY l.job_id,l.association_type,l.association_id")


def dataset_instances_sql(where, sizes=True):
	size = lambda column: f"CASE WHEN d.{column}=trunc(d.{column}) AND d.{column} BETWEEN 0 AND 9223372036854775807 THEN d.{column}::bigint END"
	return ("WITH " + dataset_links_sql(where) + ","
		" instances AS (SELECT DISTINCT dataset_instance_type,dataset_instance_id,dataset_version AS requested_version FROM links WHERE dataset_instance_id IS NOT NULL),"
		" chosen AS (SELECT i.*,COALESCE(h.dataset_id,ld.dataset_id) AS dataset_id,"
		"CASE WHEN COALESCE(h.id,ld.id) IS NULL THEN 'missing_instance' WHEN i.requested_version IS NULL THEN 'not_recorded'"
		" WHEN h.version=i.requested_version THEN 'matched_current' WHEN hh.id IS NOT NULL THEN 'matched_history' ELSE 'current_fallback' END AS version_status,"
		"CASE WHEN hh.id IS NOT NULL THEN hh.version ELSE h.version END AS observed_version,"
		"CASE WHEN hh.id IS NOT NULL THEN hh.extension ELSE COALESCE(h.extension,ld.extension) END AS extension,"
		"CASE WHEN hh.id IS NOT NULL THEN hh.metadata ELSE COALESCE(h.metadata,ld.metadata) END AS metadata,"
		"CASE WHEN hh.id IS NOT NULL THEN hh.update_time ELSE COALESCE(h.update_time,ld.update_time) END AS source_update_time"
		" FROM instances i"
		" LEFT JOIN history_dataset_association h ON i.dataset_instance_type='hda' AND h.id=i.dataset_instance_id"
		" LEFT JOIN library_dataset_dataset_association ld ON i.dataset_instance_type='ldda' AND ld.id=i.dataset_instance_id"
		" LEFT JOIN LATERAL (SELECT x.id,x.version,x.extension,x.metadata,x.update_time FROM history_dataset_association_history x"
		" WHERE x.history_dataset_association_id=h.id AND x.version=i.requested_version ORDER BY x.id DESC LIMIT 1) hh"
		" ON i.requested_version IS NOT NULL AND h.version IS DISTINCT FROM i.requested_version),"
		" decoded AS (SELECT c.*,CASE WHEN octet_length(c.metadata)>0 AND get_byte(c.metadata,0)<>128 THEN " + text_or_null("c.metadata") + " END AS body FROM chosen c),"
		" encoded AS (SELECT m.*,CASE WHEN m.metadata IS NULL OR octet_length(m.metadata)=0 THEN 'missing'"
		" WHEN get_byte(m.metadata,0)=128 THEN 'legacy_pickle'"
		" WHEN m.body IS NOT NULL AND pg_input_is_valid(m.body,'jsonb') THEN 'json_utf8' ELSE 'unknown' END AS metadata_encoding FROM decoded m),"
		" parsed AS (SELECT e.*,CASE WHEN e.metadata_encoding='json_utf8' THEN e.body::jsonb END AS doc FROM encoded e),"
		" described AS (SELECT p.*,CASE WHEN p.metadata_encoding='missing' THEN 'missing' WHEN p.metadata_encoding='legacy_pickle' THEN 'unsupported_encoding'"
		" WHEN jsonb_typeof(p.doc)='object' THEN 'available' ELSE 'invalid_json' END AS metadata_status,"
		"CASE WHEN p.version_status IN ('matched_current','matched_history') THEN 'matched_recorded_version'"
		" WHEN p.version_status='not_recorded' THEN 'current_observation_only' ELSE 'unknown' END AS job_time_correspondence,"
		+ (f"{size('file_size')} AS file_size,{size('total_size')} AS total_size,d.state AS dataset_state,d.deleted AS dataset_deleted,d.purged AS dataset_purged"
		" FROM parsed p LEFT JOIN dataset d ON d.id=p.dataset_id)" if sizes else "NULL AS no_sizes FROM parsed p)"))


def dataset_features_sql(where):
	dbkey = "doc->'dbkey'"
	return (dataset_instances_sql(where) +
		" SELECT dataset_instance_type,dataset_instance_id,dataset_id,requested_version,observed_version,version_status,extension,"
		f"CASE jsonb_typeof({dbkey}) WHEN 'string' THEN jsonb_build_array({dbkey})::text WHEN 'array' THEN ({dbkey})::text END AS dbkey_values_json,"
		"CASE WHEN metadata_status='missing' THEN 'missing' WHEN metadata_status<>'available' THEN 'unsupported_encoding'"
		f" WHEN {dbkey} IS NULL OR jsonb_typeof({dbkey})='null' THEN 'missing'"
		f" WHEN jsonb_typeof({dbkey})='string' AND {dbkey}#>>'{{}}' IN ('?','') THEN 'unspecified'"
		f" WHEN jsonb_typeof({dbkey})='string' THEN 'available'"
		f" WHEN jsonb_typeof({dbkey})<>'array' OR EXISTS (SELECT 1 FROM jsonb_array_elements({dbkey}) v WHERE jsonb_typeof(v.value) NOT IN ('string','null')) THEN 'invalid_value'"
		f" WHEN NOT EXISTS (SELECT 1 FROM jsonb_array_elements({dbkey}) v WHERE v.value NOT IN ('\"?\"'::jsonb,'\"\"'::jsonb,'null'::jsonb)) THEN 'unspecified'"
		" ELSE 'available' END AS dbkey_status,"
		f"file_size,total_size,dataset_state,dataset_deleted,dataset_purged,metadata_encoding,metadata_status,to_char(source_update_time,{TIMESTAMP}) AS source_update_time,"
		"job_time_correspondence FROM described ORDER BY dataset_instance_type,dataset_instance_id,requested_version NULLS FIRST")


def storage_sql():
	size = "COALESCE(d.total_size,d.file_size)"
	states = ",".join(f"'{state}'" for state in STORAGE_STATES)
	return f"""SELECT to_char(transaction_timestamp() AT TIME ZONE 'UTC',{TIMESTAMP}) AS observation_time,
	CASE WHEN count(*)>0 AND count({size})=0 THEN NULL ELSE COALESCE(sum({size}),0) END::text AS known_bytes,
	count(*) AS included_dataset_count,
	count(*) FILTER (WHERE d.total_size IS NULL AND d.file_size IS NULL) AS unknown_size_count,
	count(*) FILTER (WHERE d.total_size IS NULL AND d.file_size IS NOT NULL) AS fallback_size_count,
	count(*) FILTER (WHERE d.state IS NULL OR d.state NOT IN ({states})) AS scope_exception_count,
	'{STORAGE_DEFINITION}' AS definition_version
	FROM dataset d
	WHERE (d.purged=false OR d.purged IS NULL) AND COALESCE(d.external_filename,'')='' AND d.state IS DISTINCT FROM 'deferred' AND d.state IS DISTINCT FROM 'discarded'"""


def dataset_numeric_features_sql(where):
	names = ",".join(f"'{name}'" for name in NUMERIC_METADATA)
	value = "doc->f.name"
	return (dataset_instances_sql(where, sizes=False) +
		f" SELECT dataset_instance_type,dataset_instance_id,requested_version,observed_version,version_status,f.name AS feature_name,"
		f"CASE WHEN jsonb_typeof({value})='number' THEN {value}::text END AS value_raw,'count' AS unit,"
		f"CASE WHEN jsonb_typeof({value})='null' THEN 'missing' WHEN jsonb_typeof({value})<>'number' THEN 'invalid_value'"
		f" WHEN ({value})::numeric=0 THEN 'ambiguous_default' WHEN ({value})::numeric<0 OR ({value})::numeric<>trunc(({value})::numeric) THEN 'invalid_value'"
		" ELSE 'available' END AS value_status"
		f" FROM described CROSS JOIN unnest(ARRAY[{names}]) AS f(name)"
		" WHERE metadata_status='available' AND doc ? f.name ORDER BY dataset_instance_type,dataset_instance_id,requested_version NULLS FIRST,f.name")


def merge_activity(work, chunks):
	totals = {}
	for index in range(len(chunks)):
		path = work / f"user_activity-{index}.csv"
		with path.open(newline="", encoding="utf-8") as source:
			reader = csv.reader(source)
			next(reader)
			for user_id, day, imported, count in reader:
				key = (int(user_id), day, imported)
				totals[key] = totals.get(key, 0) + int(count)
		path.unlink()
	with (work / "user_activity.csv").open("w", newline="", encoding="utf-8") as target:
		writer = csv.writer(target, lineterminator="\n")
		writer.writerow(COLUMNS["user_activity"])
		for (user_id, day, imported), count in sorted(totals.items()):
			writer.writerow([user_id, day, imported, count])
	return len(totals)


def psql(sql, directory, runtime):
	try:
		p = subprocess.run(["psql", "-X", "-qAt", "-v", "ON_ERROR_STOP=1"], input=sql.encode("utf-8"), cwd=directory,
			stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=runtime,
			env={**os.environ, "PGAPPNAME": "gxadmin.job-observations", "PGOPTIONS": os.environ.get("PGOPTIONS", "") + " -c default_transaction_read_only=on"})
	except subprocess.TimeoutExpired:
		raise ValueError("source_budget_exceeded")
	if p.returncode:
		sys.stderr.write(p.stderr.decode("utf-8", "replace"))
		raise ValueError("source_query_failed")


def preflight_sql():
	return """SELECT json_build_object('postgresqlVersion',current_setting('server_version'),
	'galaxyRelease',(SELECT galaxy_version FROM public.job WHERE imported IS NOT TRUE AND galaxy_version IS NOT NULL AND galaxy_version ~ '^[0-9]+[.][0-9]+' ORDER BY id DESC LIMIT 1))
	\\g source.json
	"""


def postgresql_major(source):
	match = re.match(r"(\d+)", source.get("postgresqlVersion") or "")
	return int(match.group(1)) if match else 0


def capability(directory):
	source = json.loads((directory / "source.json").read_text())
	release = re.match(r"(\d+)\.(\d+)", source.get("galaxyRelease") or "")
	if not release or tuple(map(int, release.group(1, 2))) < (26, 1):
		raise ValueError("unsupported_galaxy_release")
	return {"formatVersion": FORMAT_VERSION, "galaxyRelease": source["galaxyRelease"], "postgresqlVersion": source["postgresqlVersion"],
		"timestampInterpretation": "UTC", "components": {n: {"schemaVersion": SCHEMA_VERSIONS.get(n, 1), "columns": cols, "status": "unsupported" if n in JSON_COMPONENTS and postgresql_major(source) < 16 else "supported"} for n, cols in COLUMNS.items()},
		"numericMetricAllowList": ALLOWLIST, "textMetrics": [], "runnerSourceColumn": "job.job_runner_name",
		"entities": {name: entity["required"] + entity["optional"] for name, entity in ENTITIES.items()},
		"failureMessages": {"types": MESSAGE_TYPES, "fields": ["type", "error_level", "exit_code"]},
		"exporterBuild": hashlib.sha256(SCRIPT_BYTES).hexdigest(), "gxadminVersion": os.environ.get("GXADMIN_EXPORT_VERSION", "unknown")}


def component_selects(request, components):
	entity = request["selection"]["entity"]
	if entity == "storage":
		if request["selection"] != {"entity": "storage", "mode": "observation"}:
			raise ValueError("unsupported_selection")
		return {"storage": storage_sql()}
	if entity == "users":
		where = selection_sql(request, "u")
		return {"users": f"SELECT u.id AS user_id,to_char(u.create_time,{TIMESTAMP}) AS create_time,to_char(u.update_time,{TIMESTAMP}) AS update_time,u.deleted,u.purged,u.active FROM galaxy_user u WHERE {where} ORDER BY u.id"}
	if entity == "job_activity":
		selection_sql(request)
		return {f"user_activity-{index}": f"SELECT j.user_id,to_char(j.create_time,'YYYY-MM-DD') AS activity_date,j.imported,count(*) AS job_count FROM job j WHERE j.id > {lo} AND j.id <= {hi} AND j.user_id IS NOT NULL GROUP BY 1,2,3"
			for index, (lo, hi) in enumerate(activity_chunks(request))}
	where = selection_sql(request)
	fields = ["j.id AS job_id", f"to_char(j.create_time,{TIMESTAMP}) AS create_time", f"to_char(j.update_time,{TIMESTAMP}) AS update_time", "j.state AS state_raw", "j.tool_id AS tool_id_raw", "j.tool_version", "j.galaxy_version", "j.destination_id", "j.handler", "j.job_runner_name AS runner_name", "j.user_id", "j.exit_code", "j.copied_from_job_id", "j.imported", "j.dynamic_tool_id", "dt.tool_format AS dynamic_tool_format"]
	pairs = ",".join(f"('{p}','{n}')" for p, n in ALLOWLIST)
	selects = {"jobs": "SELECT " + ",".join(fields) + " FROM job j LEFT JOIN dynamic_tool dt ON dt.id=j.dynamic_tool_id WHERE " + where + " ORDER BY j.id",
		"numeric_metrics": "SELECT m.id AS metric_id,m.job_id,m.plugin,m.metric_name,m.metric_value::text AS metric_value_raw FROM job_metric_numeric m JOIN job j ON j.id=m.job_id WHERE (" + where + ") AND (m.plugin,m.metric_name) IN (" + pairs + ") ORDER BY m.id",
		"job_states": f"SELECT h.id AS state_history_id,h.job_id,to_char(h.create_time,{TIMESTAMP}) AS create_time,h.state AS state_raw FROM job_state_history h JOIN job j ON j.id=h.job_id WHERE (" + where + ") ORDER BY h.id",
		"failure_evidence": failure_evidence_sql(where),
		"job_datasets": job_datasets_sql(where),
		"dataset_features": dataset_features_sql(where),
		"dataset_numeric_features": dataset_numeric_features_sql(where)}
	return {name: selects[name] for name in components}


def export(request, output):
	request = {**DEFAULTS, **request}
	components = requested_components(request)
	selects = component_selects(request, components)
	if output.exists():
		raise ValueError("output_already_exists")
	output.parent.mkdir(parents=True, exist_ok=True)
	work = Path(tempfile.mkdtemp(prefix=".job-observations-", dir=output.parent))
	try:
		sql = "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSET LOCAL search_path=public,pg_catalog;\nSET LOCAL timezone='UTC';\nSET LOCAL bytea_output='hex';\n"
		sql += f"SET LOCAL statement_timeout={int(request['statementTimeoutMs'])};\nSET LOCAL lock_timeout={int(request['lockTimeoutMs'])};\n"
		sql += preflight_sql()
		sql += f"SELECT json_build_object('observedAt',to_char(transaction_timestamp() AT TIME ZONE 'UTC',{TIMESTAMP}),'snapshotId',pg_current_snapshot()::text)\n\\g snapshot.json\n"
		sql += "SELECT current_setting('server_version_num')::int >= 160000 AS json_validation\n\\gset\n"
		for index, (name, select) in enumerate(selects.items()):
			copy = "COPY (" + select + ") TO STDOUT WITH (FORMAT csv,HEADER true,ENCODING 'UTF8')\n\\g " + name + f".csv\n\\set rows_{index} :ROW_COUNT\n"
			sql += f"\\if :json_validation\n{copy}\\else\n\\set rows_{index} -1\n\\endif\n" if name in JSON_COMPONENTS else copy
		sql += "SELECT json_build_object(" + ",".join(f"'{name}',:rows_{index}" for index, name in enumerate(selects)) + ")\n\\g counts.json\nCOMMIT;\n"
		psql(sql, work, request["maxRuntimeSeconds"])
		cap = capability(work)
		snapshot = json.loads((work / "snapshot.json").read_text())
		counts = json.loads((work / "counts.json").read_text())
		if -1 in counts.values():
			raise ValueError("unsupported_postgresql_for_json_components")
		if "user_activity" in components:
			counts = {"user_activity": merge_activity(work, activity_chunks(request))}
		primary = ENTITIES[request["selection"]["entity"]]["required"][0]
		if counts[primary] > request["maxRows"]:
			raise ValueError("row_budget_exceeded")
		for file in ["source.json", "snapshot.json", "counts.json"]:
			(work / file).unlink()
		metadata = {"formatVersion": FORMAT_VERSION, "selection": request["selection"], "components": components,
			"observedAt": snapshot["observedAt"], "snapshotId": snapshot["snapshotId"], "capabilities": cap, "rows": counts}
		(work / "metadata.json").write_bytes(encode(metadata))
		if sum(f.stat().st_size for f in work.iterdir()) > request["maxOutputBytes"]:
			raise ValueError("output_budget_exceeded")
		os.rename(work, output)
		return metadata
	finally:
		if work.exists():
			shutil.rmtree(work)


def bounds_sql(created_before=None, creation_floor=None):
	def utc(value):
		parsed = datetime.fromisoformat(value)
		return parsed.replace(tzinfo=timezone.utc) if parsed.tzinfo is None else parsed.astimezone(timezone.utc)
	where = ""
	properties = ""
	if created_before:
		cutoff = utc(created_before)
		where = f"WHERE create_time <= '{cutoff.strftime('%Y-%m-%d %H:%M:%S.%f')}'::timestamp AND imported IS NOT TRUE"
		properties += f",'createdBefore','{cutoff.strftime('%Y-%m-%dT%H:%M:%S.%fZ')}'"
	sql = ""
	if creation_floor:
		floor = utc(creation_floor)
		date = floor.strftime('%Y-%m-%d %H:%M:%S.%f')
		sql = f"""DO $$
		DECLARE low_id bigint := 1; high_id bigint; middle_id bigint; floor_id bigint; sample record;
		BEGIN
		  SELECT COALESCE(max(id),0)+1 INTO high_id FROM public.job;
		  WHILE low_id < high_id LOOP
		    middle_id := low_id + (high_id-low_id)/2;
		    SELECT id,create_time INTO sample FROM public.job WHERE id >= middle_id AND imported IS NOT TRUE ORDER BY id LIMIT 1;
		    IF NOT FOUND OR sample.create_time >= '{date}'::timestamp THEN high_id := middle_id;
		    ELSE low_id := sample.id+1; END IF;
		  END LOOP;
		  SELECT id INTO floor_id FROM public.job WHERE id >= low_id AND create_time >= '{date}'::timestamp AND imported IS NOT TRUE ORDER BY id LIMIT 1;
		  PERFORM set_config('gxadmin.floor_id',COALESCE(floor_id::text,''),true);
		END $$;
		"""
		properties += f",'floor','{floor.strftime('%Y-%m-%dT%H:%M:%S.%fZ')}', 'floorId',NULLIF(current_setting('gxadmin.floor_id'),'')"
	return sql + f"SELECT json_build_object('entity','jobs','maxId',COALESCE((SELECT id FROM public.job {where} ORDER BY id DESC LIMIT 1),0)::text,'maxUserId',COALESCE((SELECT max(id) FROM public.galaxy_user),0)::text{properties})\n\\g bounds.json\n"


def main():
	mode = sys.argv[1]
	if mode == "export":
		if len(sys.argv) == 5:
			request = {"selection": {"entity": "jobs", "mode": "id_range", "lowExclusive": sys.argv[2], "highInclusive": sys.argv[3]}}
			output = sys.argv[4]
		else:
			request, output = json.loads(Path(sys.argv[2]).read_text()), sys.argv[3]
		export(request, Path(output).resolve())
		return
	with tempfile.TemporaryDirectory(prefix="gxadmin-observations-") as tmp:
		work = Path(tmp)
		sql = "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSET LOCAL timezone='UTC';\nSET LOCAL statement_timeout='30s';\nSET LOCAL lock_timeout='3s';\n" + preflight_sql()
		if mode == "bounds":
			sql += bounds_sql(*sys.argv[2:])
		sql += "COMMIT;\n"
		psql(sql, work, 60)
		print(encode(json.loads((work / "bounds.json").read_text()) if mode == "bounds" else capability(work)).decode())


SCRIPT_BYTES = os.environ.get("GXADMIN_OBSERVATION_PROGRAM", "job-observation-export-v1").encode()
if __name__ == "__main__":
	try:
		main()
	except Exception as exc:
		print("Exception running job observations:", type(exc).__name__, str(exc), file=sys.stderr)
		sys.exit(1)
