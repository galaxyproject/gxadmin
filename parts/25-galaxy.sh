registered_subcommands="$registered_subcommands galaxy"
_galaxy_short_help="Galaxy Administration"


galaxy_cleanup() { ## [days] [--gdpr]: Cleanup histories/hdas/etc for past N days (default=30)
	handle_help "$@" <<-EOF
		Cleanup histories/hdas/etc for past N days using the python objects-based method

		With --gdpr, deleted users are purged with pgcleanup's purge_deleted_users_gdpr
		action, which also replaces their email and username with a hash. This needs the
		pgcrypto extension in the Galaxy database.
	EOF

	days=30
	purge_users=purge_deleted_users
	for arg in "$@"; do
		case "$arg" in
			--gdpr) purge_users=purge_deleted_users_gdpr ;;
			*) days=$arg ;;
		esac
	done

	assert_set_env GALAXY_ROOT
	assert_set_env GALAXY_LOG_DIR
	mkdir -p $GALAXY_LOG_DIR

	run_date=$(date --rfc-3339=seconds)

	for action in delete_userless_histories delete_exported_histories $purge_users purge_deleted_histories purge_deleted_hdas purge_historyless_hdas purge_hdas_of_purged_histories delete_datasets purge_datasets; do
		start_time=$(date +%s)
		cd "$GALAXY_ROOT";
		$GXADMIN_PYTHON \
			"$GALAXY_ROOT/scripts/cleanup_datasets/pgcleanup.py" \
			-U \
			-o "$days" \
			-l "$GALAXY_LOG_DIR" \
			-s $action \
			-w 128MB \
			 >> "$GALAXY_LOG_DIR/cleanup-${run_date}-${action}.log" \
			2>> "$GALAXY_LOG_DIR/cleanup-${run_date}-${action}.err";
		finish_time=$(date +%s)
		runtime=$(( finish_time - start_time ))

		# Something that telegraf can consume
		ec=$?
		if (( ec == 0 )); then
			echo "cleanup_datasets,group=$action success=1,runtime=$runtime"
		else
			echo "cleanup_datasets,group=$action success=0,runtime=$runtime"
		fi
	done
}

galaxy_encode() { ## <encoded-id>: Encode an ID
	meta <<-EOF
		ADDED: 17
	EOF
	handle_help "$@" <<-EOF
		Encode an unecoded ID

		    $ GALAXY_CONFIG_FILE=/srv/galaxy/config/galaxy.yml GALAXY_ROOT=/srv/galaxy/server gxadmin galaxy encode 123
		    6fe4eea8c591a9c4
	EOF

	assert_set_env VIRTUAL_ENV
	assert_set_env GALAXY_ROOT
	assert_set_env GALAXY_CONFIG_FILE

	assert_count $# 1 "Missing ID"

	galaxy_encode_id "$1"
}

galaxy_decode() { ## <encoded-id>: Decode an encoded ID
	meta <<-EOF
		ADDED: 17
	EOF
	handle_help "$@" <<-EOF
		Encode an unecoded ID

		    $ GALAXY_CONFIG_FILE=/srv/galaxy/config/galaxy.yml GALAXY_ROOT=/srv/galaxy/server gxadmin galaxy decode 6fe4eea8c591a9c4
		    123
	EOF

	assert_set_env VIRTUAL_ENV
	assert_set_env GALAXY_ROOT
	assert_set_env GALAXY_CONFIG_FILE

	assert_count $# 1 "Missing ID"

	galaxy_decode_id "$1"
}

galaxy_migrate-tool-install-to-sqlite() { ## : Converts normal potsgres toolshed repository tables into the SQLite version
	meta <<-EOF
		ADDED: 12
	EOF
	handle_help "$@" <<-EOF
		    $ gxadmin migrate-tool-install-to-sqlite
		    Creating new sqlite database: galaxy_install.sqlite
		    Migrating tables
		      export: tool_shed_repository
		      import: tool_shed_repository
		      ...
		      export: repository_repository_dependency_association
		      import: repository_repository_dependency_association
		    Complete
	EOF

	# Export tables
	if [[ -f  galaxy_install.sqlite ]]; then
		error "galaxy_install.sqlite exists, not overwriting"
		exit 1
	fi

	success "Creating new sqlite database: galaxy_install.sqlite"
	empty_schema=$(mktemp)
	echo "
	PRAGMA foreign_keys=OFF;
	BEGIN TRANSACTION;
	CREATE TABLE migrate_version (
		repository_id VARCHAR(250) NOT NULL,
		repository_path TEXT,
		version INTEGER,
		PRIMARY KEY (repository_id)
	);
	CREATE TABLE tool_shed_repository (
		id INTEGER NOT NULL,
		create_time DATETIME,
		update_time DATETIME,
		tool_shed VARCHAR(255),
		name VARCHAR(255),
		description TEXT,
		owner VARCHAR(255),
		changeset_revision VARCHAR(255),
		deleted BOOLEAN,
		metadata BLOB,
		includes_datatypes BOOLEAN,
		installed_changeset_revision VARCHAR(255),
		uninstalled BOOLEAN,
		dist_to_shed BOOLEAN,
		ctx_rev VARCHAR(10),
		status VARCHAR(255),
		error_message TEXT,
		tool_shed_status BLOB,
		PRIMARY KEY (id),
		CHECK (deleted IN (0, 1))
	);
	CREATE TABLE tool_version (
		id INTEGER NOT NULL,
		create_time DATETIME,
		update_time DATETIME,
		tool_id VARCHAR(255),
		tool_shed_repository_id INTEGER,
		PRIMARY KEY (id),
		FOREIGN KEY(tool_shed_repository_id) REFERENCES tool_shed_repository (id)
	);
	CREATE TABLE tool_version_association (
		id INTEGER NOT NULL,
		tool_id INTEGER NOT NULL,
		parent_id INTEGER NOT NULL,
		PRIMARY KEY (id),
		FOREIGN KEY(tool_id) REFERENCES tool_version (id),
		FOREIGN KEY(parent_id) REFERENCES tool_version (id)
	);
	CREATE TABLE migrate_tools (
		repository_id VARCHAR(255),
		repository_path TEXT,
		version INTEGER
	);
	CREATE TABLE tool_dependency (
		id INTEGER NOT NULL,
		create_time DATETIME,
		update_time DATETIME,
		tool_shed_repository_id INTEGER NOT NULL,
		name VARCHAR(255),
		version VARCHAR(40),
		type VARCHAR(40),
		status VARCHAR(255),
		error_message TEXT,
		PRIMARY KEY (id),
		FOREIGN KEY(tool_shed_repository_id) REFERENCES tool_shed_repository (id)
	);
	CREATE TABLE repository_dependency (
		id INTEGER NOT NULL,
		create_time DATETIME,
		update_time DATETIME,
		tool_shed_repository_id INTEGER NOT NULL,
		PRIMARY KEY (id),
		FOREIGN KEY(tool_shed_repository_id) REFERENCES tool_shed_repository (id)
	);
	CREATE TABLE repository_repository_dependency_association (
		id INTEGER NOT NULL,
		create_time DATETIME,
		update_time DATETIME,
		tool_shed_repository_id INTEGER,
		repository_dependency_id INTEGER,
		PRIMARY KEY (id),
		FOREIGN KEY(tool_shed_repository_id) REFERENCES tool_shed_repository (id),
		FOREIGN KEY(repository_dependency_id) REFERENCES repository_dependency (id)
	);
	CREATE INDEX ix_tool_shed_repository_name ON tool_shed_repository (name);
	CREATE INDEX ix_tool_shed_repository_deleted ON tool_shed_repository (deleted);
	CREATE INDEX ix_tool_shed_repository_tool_shed ON tool_shed_repository (tool_shed);
	CREATE INDEX ix_tool_shed_repository_changeset_revision ON tool_shed_repository (changeset_revision);
	CREATE INDEX ix_tool_shed_repository_owner ON tool_shed_repository (owner);
	CREATE INDEX ix_tool_shed_repository_includes_datatypes ON tool_shed_repository (includes_datatypes);
	CREATE INDEX ix_tool_version_tool_shed_repository_id ON tool_version (tool_shed_repository_id);
	CREATE INDEX ix_tool_version_association_tool_id ON tool_version_association (tool_id);
	CREATE INDEX ix_tool_version_association_parent_id ON tool_version_association (parent_id);
	CREATE INDEX ix_tool_dependency_tool_shed_repository_id ON tool_dependency (tool_shed_repository_id);
	CREATE INDEX ix_repository_dependency_tool_shed_repository_id ON repository_dependency (tool_shed_repository_id);
	CREATE INDEX ix_repository_repository_dependency_association_tool_shed_repository_id ON repository_repository_dependency_association (tool_shed_repository_id);
	CREATE INDEX ix_repository_repository_dependency_association_repository_dependency_id ON repository_repository_dependency_association (repository_dependency_id);
	COMMIT;
	" > "${empty_schema}"
	sqlite3 galaxy_install.sqlite < "${empty_schema}"
	rm "${empty_schema}"

	success "Migrating tables"

	# tool_shed_repository is special :(
	table=tool_shed_repository
	success "  export: ${table}"
	export_csv=$(mktemp /tmp/tmp.gxadmin.${table}.XXXXXXXXXXX)
	psql -c "COPY (select
		id, create_time, update_time, tool_shed, name, description, owner, changeset_revision, case when deleted then 1 else 0 end, metadata, includes_datatypes, installed_changeset_revision, uninstalled, dist_to_shed, ctx_rev, status, error_message, tool_shed_status from $table) to STDOUT with CSV" > "$export_csv";

	success "  import: ${table}"
	echo ".mode csv
.import ${export_csv} ${table}" | sqlite3 galaxy_install.sqlite
	ec=$?
	if (( ec == 0 )); then
		rm "${export_csv}";
	else
		error "  sql: ${export_csv}"
	fi

	sqlite3 galaxy_install.sqlite "insert into migrate_version values ('ToolShedInstall', 'lib/galaxy/model/tool_shed_install/migrate', 17)"
	# the rest are sane!
	for table in {tool_version,tool_version_association,migrate_tools,tool_dependency,repository_dependency,repository_repository_dependency_association}; do
		success "  export: ${table}"
		export_csv=$(mktemp /tmp/tmp.gxadmin.${table}.XXXXXXXXXXX)
		psql -c "COPY (select * from $table) to STDOUT with CSV" > "$export_csv";

		success "  import: ${table}"
		echo ".mode csv
.import ${export_csv} ${table}" | sqlite3 galaxy_install.sqlite
		ec=$?
		if (( ec == 0 )); then
			rm "${export_csv}"
		else
			error "  sql: ${export_csv}"
		fi
	done

	success "Complete"
}

galaxy_migrate-tool-install-from-sqlite() { ## [sqlite-db]: Converts SQLite version into normal potsgres toolshed repository tables
	handle_help "$@" <<-EOF
		    $ gxadmin migrate-tool-install-from-sqlite db.sqlite
		    Migrating tables
		      export: tool_shed_repository
		      import: tool_shed_repository
		      ...
		      export: repository_repository_dependency_association
		      import: repository_repository_dependency_association
		    Complete
	EOF
	assert_count $# 1 "Must provide database"

	success "Migrating tables"

	# Truncate first, since need to be removed in a specific ordering (probably
	# cascade would work but cascade is SCARY)
	psql -c "TRUNCATE TABLE repository_repository_dependency_association, repository_dependency, tool_dependency, migrate_tools, tool_version_association, tool_version, tool_shed_repository"
	ec1=$?

	# If you truncate this one, then it also removes galaxy codebase version,
	# breaking everything.
	psql -c "delete from migrate_version where repository_id = 'ToolShedInstall'"
	ec2=$?

	if (( ec1 == 0  && ec2 == 0 )); then
		success "  Cleaned"
	else
		error "  Failed to clean"
	fi

	# Then load data in same 'safe' order as in sqlite version
	for table in {migrate_version,tool_shed_repository,tool_version,tool_version_association,migrate_tools,tool_dependency,repository_dependency,repository_repository_dependency_association}; do
		success "  export: ${table}"
		export_csv=$(mktemp /tmp/tmp.gxadmin.${table}.XXXXXXXXXXX)

		# Name the columns: their order differs between the sqlite and postgres schemas.
		columns=$(sqlite3 "$1" "select group_concat(name, ',') from pragma_table_info('$table')")

		if [[ "$table" == "tool_shed_repository" ]]; then
			# Might have json instead of hexencoded json
			sqlite3 -csv -header "$1" "select $columns from $table" | python3 -c "$hexencode_bytea" metadata tool_shed_status > "$export_csv";
			if (( PIPESTATUS[0] != 0 || PIPESTATUS[1] != 0 )); then
				error "  csv: ${export_csv}"
				break
			fi
		elif [[ "$table" == "tool_version" ]]; then
			# Might have null values quoted as empty string
			sqlite3 -csv -header "$1" "select $columns from $table" | sed 's/""$//' > "$export_csv";
		else
			sqlite3 -csv -header "$1" "select $columns from $table" > "$export_csv";
		fi

		psql -c "COPY $table ($columns) FROM STDIN with CSV HEADER" < "$export_csv";
		ec=$?

		if (( ec == 0 )); then
			rm "${export_csv}"
			success "  import: ${table}"
		else
			error "  csv: ${export_csv}"
			break
		fi
	done

	# Newer Galaxy tracks the install schema with alembic, in its own branch.
	if [[ -n "$(sqlite3 "$1" "select name from sqlite_master where name = 'alembic_version'")" ]]; then
		for revision in $(sqlite3 "$1" "select version_num from alembic_version"); do
			psql -c "INSERT INTO alembic_version (version_num) SELECT '$revision' WHERE NOT EXISTS (SELECT 1 FROM alembic_version WHERE version_num = '$revision')"
			success "  alembic: $revision"
		done
	fi

	# Update sequences
	success "Updating sequences"
	for table in {tool_shed_repository,tool_version,tool_version_association,tool_dependency,repository_dependency,repository_repository_dependency_association}; do
		psql -c "SELECT setval('${table}_id_seq', (SELECT MAX(id) FROM ${table}));"
	done

	success "Comparing table counts"

	for table in {migrate_version,tool_shed_repository,tool_version,tool_version_association,migrate_tools,tool_dependency,repository_dependency,repository_repository_dependency_association}; do
		# Postgres' migrate_version also holds Galaxy's own row.
		where=""
		if [[ "$table" == "migrate_version" ]]; then
			where="where repository_id = 'ToolShedInstall'"
		fi
		postgres=$(psql -c "COPY (select count(*) from $table $where) to STDOUT with CSV")
		sqlite=$(sqlite3 -csv "$1" "select count(*) from $table $where")

		if (( postgres == sqlite )); then
			success "  $table: $postgres == $sqlite"
		else
			error "  $table: $postgres != $sqlite"
		fi
	done

	success "Complete"
}

galaxy_amqp-test() { ## <amqp_url>: Test a given AMQP URL for connectivity
	handle_help "$@" <<-EOF
		**Note**: must be run in Galaxy Virtualenv

		Simple script to test an AMQP URL. If connection works, it will
		immediately exit with a python object:

		    $ gxadmin galaxy amqp-test pyamqp://user:pass@host:port/vhost
		    <kombu.transport.pyamqp.Channel object at 0x7fe56a836290>

		    $ gxadmin galaxy amqp-test pyamqp://user:pass@host:port/vhost?ssl=1
		    <kombu.transport.pyamqp.Channel object at 0x7fe56a836290>

		Some errors look weird:

		*wrong password*:

		    $ gxadmin galaxy amqp-test ...
		    Traceback
		    ...
		    amqp.exceptions.AccessRefused: (0, 0): (403) ACCESS_REFUSED - Login was refused using authentication mechanism AMQPLAIN. For details see the broker logfile.

		*wrong host*, *inaccessible host*, basically any other problem:

		    $ gxadmin galaxy amqp-test ...
		    [hangs forever]

		Basically any error results in a hang forever. It is recommended you run it with a timeout:

		    $ timeout 1 gxadmin galaxy amqp-test
		    $

	EOF
	assert_count $# 1 "Must provide URL"

	URL="$1"

	script=$(cat <<EOF
from kombu import Connection
from kombu import Exchange

with Connection('$URL') as conn:
	print(conn.default_channel)
EOF
)

	python -c "$script"
}


galaxy_cleanup-jwd() { ## <working_dir> [1|months ago]: (NEW) Cleanup job working directories
	handle_help "$@" <<-EOF
		Scans through a provided job working directory subfolder, e.g.
		job_working_directory/ without the 005 subdir to find all folders which
		were changed less recently than N months.

		 Then it takes the first 1000 entries and cleans them up. This was more
		of a hack to handle the fact that the list produced by find is really
		long, and the for loop hangs until it's done generating the list.
	EOF

	assert_count_ge $# 1 "Must supply at least working dir"

	jwd=$1
	months=${2:-1}

	# scan a given directory for jwds.
	for possible_dir in $(find "$jwd" -maxdepth 3 -mindepth 3  -not -newermt "$months month ago" | grep -v _cleared_contents | head -n 1000); do
			job_id=$(basename "$possible_dir")
			if [[ "$job_id" =~ ^[0-9]{3,}$ ]]; then
					state=$(psql -c "COPY (select state from job where id = $job_id) to STDOUT with CSV")
					if [[ "$state" == "error" ]] || [[ "$state" == "ok" ]] || [[ "$state" == "deleted" ]] || [[ "$state" == "paused" ]] || [[ "$state" == "new_manually_dropped" ]]; then
							echo "- $possible_dir $job_id $state"
							rm -rf "$possible_dir"
					else
							echo "? $possible_dir $job_id $state"
					fi
			fi
	done
}

galaxy_fix-conda-env() { ## <conda_dir/envs/>: Fix broken conda environments
	meta <<-EOF
		ADDED: 15
	EOF
	handle_help "$@" <<-EOF
		Fixes any broken conda environments which are missing the activate scripts in their correct locations.

		MUST end in /envs/
	EOF

	conda_dir=$(dirname $1)

	for i in $(find ${conda_dir}/envs/ -mindepth 1 -maxdepth 1 -type d);
	do
		if [[ ! -f $i/bin/conda ]]; then
			${conda_dir}/bin/conda ..checkenv bash $i
		fi
	done
}

galaxy_fav-tools() { ## : Favourite tools in Galaxy DB
	meta <<-EOF
		ADDED: 15
	EOF
	handle_help "$@" <<-EOF
		What are people's fav tools
	EOF

	psql -qAt -c "select value::json->'tools' from user_preference where name = 'favorites'" | jq -s add | jq '. | @tsv' -r | sed 's/\t/\n/g' | sort | uniq -c | sort -n
}

galaxy_ie-list() { ## : List GIEs
	meta <<-EOF
		ADDED: 15
	EOF
	handle_help "$@" <<-EOF
		List running IEs (based on output of queue-detail)

		    $ gxadmin local ie-list
		    running  6134209  jupyter_notebook  helena-rasche

	EOF

	gxadmin query queue-detail  | grep interactive | awk -F'|' '{print $1" "$2" "$4" "$5}' | sed 's/interactive_tool_//g' | column -t
}

galaxy_ie-show() { ## [gie-galaxy-job-id]: Report on a GIE [HTCondor Only!]
	meta <<-EOF
		ADDED: 15
	EOF
	handle_help "$@" <<-EOF
		The new versions of IEs are IMPOSSIBLE to track down, so here's a handy
		function for you to make you hate life a lil bit less.


		    $ gxadmin local ie-show 6134209
		    Galaxy ID: 6134209
		    Condor ID: 1489026
		    Container: jupyter_notebook
		    Running on: cn032.bi.uni-freiburg.de
		    Job script: /data/dnb01/galaxy_db/pbs/galaxy_6134209.sh
		    Working dir: /data/dnb02/galaxy_db/job_working_directory/006/134/6134209
		    Runtime:
		    {
		      8888: {
		        host: 132.230.68.65,
		        port: 1035,
		        protocol: tcp,
		        tool_port: 8888
		      }
		    }

		    Mapping
		    Key: aaaabbbbccccdddd
		    KeyType: interactivetoolentrypoint
		    Token: 00001111222233334444555566667777
		    URL: https://aaaabbbbccccdddd-00001111222233334444555566667777.interactivetoolentrypoint.interactivetool.usegalaxy.eu

		It's probably only going to work for us? Sorry :)
	EOF

	assert_set_env GALAXY_CONFIG_FILE

	id=$1

	cluster_id=$(gxadmin jsonquery queue-detail | jq ".[] | select(.id == $1) | .extid" -r)
	cluster_id_c=$(echo -n "$cluster_id" | wc -c)
	echo "Galaxy ID: $id"
	echo "Condor ID: $cluster_id"
	if (( cluster_id_c  == 0 )); then
		exit 1
	fi

	container=$(condor_q $cluster_id -autoformat JobDescription | sed 's/interactive_tool_//g')
	echo "Container: $container"
	running_on=$(condor_q $cluster_id -autoformat RemoteHost | sed 's/.*@//g')
	echo "Running on: $running_on"

	job_script=$(condor_q $cluster_id -autoformat Cmd)
	echo "Job script: $job_script"

	working_dir=$(grep ^cd $job_script | grep working_directory | sed 's/^cd //g')
	echo "Working dir: $working_dir"

	echo "Runtime:"
	cat $working_dir/container_runtime.json  | jq -S

	port=$(cat $working_dir/container_runtime.json  | jq .[].port -r)
	host=$(cat $working_dir/container_runtime.json  | jq .[].host -r)

	echo
	echo "Mapping"

	token=$(gxadmin tsvquery q "select token from interactivetool_entry_point where job_id = $id")

	data_dir=$(cat "$GALAXY_CONFIG_FILE" | grep interactivetools_map |cut -f2 -d'='| tr -d " ")

	key=$(sqlite3 $data_dir 'select key from gxitproxy where token="'$token'"')
	key_type=$(sqlite3 $data_dir 'select key_type from gxitproxy where token="'$token'"')
	token=$(sqlite3 $data_dir 'select token from gxitproxy where token="'$token'"')

	echo "Key: $key"
	echo "KeyType: $key_type"
	echo "Token: $token"

	echo "URL: https://${key}-${token}.${key_type}.interactivetool.usegalaxy.eu"
}

galaxy_prune-gxit-routes() { ##? <interactivetools_map>: Prunes dead routes
	meta <<-EOF
		ADDED: 19
	EOF
	handle_help "$@" <<-EOF
	EOF

	gxadmin tsvquery q "select token from interactivetool_entry_point left join job on job.id = job_id where job.state != 'running'" | \
	  xargs -n 1 -I {} sqlite3 $arg_interactivetools_map "delete from gxitproxy where token = '{}'"
}

galaxy_job-observation-capabilities() { ## : Display supported observation fields
	handle_help "$@" <<-EOF
		Display supported observation fields

		$ gxadmin galaxy job-observation-capabilities
		{
			"components": {
				"dataset_features": {
					"columns": [
						"dataset_instance_type",
						"dataset_instance_id",
						"dataset_id",
						"requested_version",
						"observed_version",
						"version_status",
						"extension",
						"dbkey_values_json",
						"dbkey_status",
						"file_size",
						"total_size",
						"dataset_state",
						"dataset_deleted",
						"dataset_purged",
						"metadata_encoding",
						"metadata_status",
						"source_update_time",
						"job_time_correspondence"
					],
					"schemaVersion": 1,
					"status": "supported"
				},
				"dataset_numeric_features": {
					"columns": [
						"dataset_instance_type",
						"dataset_instance_id",
						"requested_version",
						"observed_version",
						"version_status",
						"feature_name",
						"value_raw",
						"unit",
						"value_status"
					],
					"schemaVersion": 1,
					"status": "supported"
				},
				"failure_evidence": {
					"columns": [
						"job_id",
						"evidence_source",
						"evidence_index",
						"code_raw",
						"exit_code",
						"severity_raw",
						"limit_value_raw",
						"limit_unit_raw",
						"enforcement_status",
						"evidence_status"
					],
					"schemaVersion": 1,
					"status": "supported"
				},
				"job_datasets": {
					"columns": [
						"association_type",
						"association_id",
						"job_id",
						"direction",
						"role_raw",
						"dataset_instance_type",
						"dataset_instance_id",
						"dataset_id",
						"dataset_version",
						"resolution_status"
					],
					"schemaVersion": 1,
					"status": "supported"
				},
				"job_states": {
					"columns": [
						"state_history_id",
						"job_id",
						"create_time",
						"state_raw"
					],
					"schemaVersion": 1,
					"status": "supported"
				},
				"jobs": {
					"columns": [
						"job_id",
						"create_time",
						"update_time",
						"state_raw",
						"tool_id_raw",
						"tool_version",
						"galaxy_version",
						"destination_id",
						"handler",
						"runner_name",
						"user_id",
						"exit_code",
						"copied_from_job_id",
						"imported",
						"dynamic_tool_id",
						"dynamic_tool_format"
					],
					"schemaVersion": 2,
					"status": "supported"
				},
				"numeric_metrics": {
					"columns": [
						"metric_id",
						"job_id",
						"plugin",
						"metric_name",
						"metric_value_raw"
					],
					"schemaVersion": 1,
					"status": "supported"
				},
				"storage": {
					"columns": [
						"observation_time",
						"known_bytes",
						"included_dataset_count",
						"unknown_size_count",
						"fallback_size_count",
						"scope_exception_count",
						"definition_version"
					],
					"schemaVersion": 1,
					"status": "supported"
				},
				"user_activity": {
					"columns": [
						"user_id",
						"activity_date",
						"imported",
						"job_count"
					],
					"schemaVersion": 1,
					"status": "supported"
				},
				"users": {
					"columns": [
						"user_id",
						"create_time",
						"update_time",
						"deleted",
						"purged",
						"active"
					],
					"schemaVersion": 1,
					"status": "supported"
				}
			},
			"entities": {
				"job_activity": [
					"user_activity"
				],
				"jobs": [
					"jobs",
					"numeric_metrics",
					"job_states",
					"failure_evidence",
					"job_datasets",
					"dataset_features",
					"dataset_numeric_features"
				],
				"storage": [
					"storage"
				],
				"users": [
					"users"
				]
			},
			"exporterBuild": "2835985b4487369d50a1c619d6e3bd07f6e0390e5ce3a32f7f2085cd9bba64c1",
			"failureMessages": {
				"fields": [
					"type",
					"error_level",
					"exit_code"
				],
				"types": [
					"regex",
					"exit_code",
					"max_discovered_files",
					"output_collection_security",
					"output_discovery",
					"stdio_read_error",
					"unknown_datatype",
					"runtime_environment_warning"
				]
			},
			"formatVersion": 1,
			"galaxyRelease": "26.2",
			"gxadminVersion": "24",
			"numericMetricAllowList": [
				[
					"core",
					"runtime_seconds"
				],
				[
					"core",
					"galaxy_slots"
				],
				[
					"core",
					"galaxy_memory_mb"
				],
				[
					"core",
					"start_epoch"
				],
				[
					"core",
					"end_epoch"
				],
				[
					"core",
					"resubmission_count"
				],
				[
					"cgroup",
					"cpuacct.usage"
				],
				[
					"cgroup",
					"cpu.stat.usage_usec"
				],
				[
					"cgroup",
					"cpu.stat.user_usec"
				],
				[
					"cgroup",
					"cpu.stat.system_usec"
				],
				[
					"cgroup",
					"memory.max_usage_in_bytes"
				],
				[
					"cgroup",
					"memory.peak"
				],
				[
					"cgroup",
					"memory.memsw.max_usage_in_bytes"
				],
				[
					"cgroup",
					"memory.limit_in_bytes"
				],
				[
					"cgroup",
					"memory.memsw.limit_in_bytes"
				],
				[
					"cgroup",
					"memory.max"
				],
				[
					"cgroup",
					"memory.failcnt"
				],
				[
					"cgroup",
					"memory.events.oom"
				],
				[
					"cgroup",
					"memory.events.oom_kill"
				],
				[
					"cgroup",
					"memory.oom_control.oom_kill"
				],
				[
					"cgroup",
					"memory.oom_control.oom_kill_disable"
				],
				[
					"cgroup",
					"memory.oom_control.under_oom"
				],
				[
					"cpuinfo",
					"processor_count"
				],
				[
					"meminfo",
					"memtotal"
				],
				[
					"meminfo",
					"swaptotal"
				]
			],
			"postgresqlVersion": "17.2 (Debian 17.2-1.pgdg110+1)",
			"runnerSourceColumn": "job.job_runner_name",
			"textMetrics": [],
			"timestampInterpretation": "UTC"
		}
	EOF
	GXADMIN_EXPORT_VERSION=$(version) GXADMIN_OBSERVATION_PROGRAM="$job_observation_program" "$GXADMIN_PYTHON" -c "$job_observation_program" capabilities || exit $?
}

galaxy_job-observation-bounds() { ##? [created-before] [creation-floor]:  Get the highest job ID
	handle_help "$@" <<-EOF
		Get the highest job ID and highest user id. Highest user id is ignores optional args.

		When providing created-before, the query will return the highest job ID at or before that cutoff.

		When providing creation-floor, the query will return the first job ID at or after that value.

		$ gxadmin galaxy job-observation-bounds
		{"entity":"jobs","maxId":"16","maxUserId":"5"}

		$ gxadmin galaxy job-observation-bounds 2026-11-05T00:00:00Z  2026-01-01T00:00:00Z
		{"createdBefore":"2026-11-05T00:00:00.000000Z","entity":"jobs","floor":"2026-01-01T00:00:00.000000Z","floorId":"1","maxId":"0","maxUserId":"5"}
	EOF
	GXADMIN_EXPORT_VERSION=$(version) GXADMIN_OBSERVATION_PROGRAM="$job_observation_program" "$GXADMIN_PYTHON" -c "$job_observation_program" bounds "$@" || exit $?
}

galaxy_export-job-observations() { ##? <low-job-ID|request-json> <high-job-ID|output-directory> [output-directory]: Export job metrics in CSV files.
	handle_help "$@" <<-EOF
		Export job metrics in CSV files.

		$ cat request.json
		{"selection":{"entity":"jobs","mode":"id_range","lowExclusive":"8","highInclusive":"12"},"components":["jobs","numeric_metrics","job_states","failure_evidence"]}

		$ gxadmin galaxy export-job-observations request.json /tmp/jobs-out

		$ ls -l /tmp/jobs-out/
		total 20
		-rw-r--r-- 1 galaxy galaxy  281 Dec 10 21:44 failure_evidence.csv
		-rw-r--r-- 1 galaxy galaxy  626 Dec 10 21:44 jobs.csv
		-rw-r--r-- 1 galaxy galaxy   46 Dec 10 21:44 job_states.csv
		-rw-r--r-- 1 galaxy galaxy 2804 Dec 10 21:44 metadata.json
		-rw-r--r-- 1 galaxy galaxy  199 Dec 10 21:44 numeric_metrics.csv

		$ cat /tmp/jobs-out/failure_evidence.csv
		job_id,evidence_source,evidence_index,code_raw,exit_code,severity_raw,limit_value_raw,limit_unit_raw,enforcement_status,evidence_status
		10,job_messages,0,exit_code,1,3,,,unknown,observed
		11,job_messages,0,regex,,1,,,unknown,observed
		12,job_messages,0,,,,,,unknown,unsupported_type

		$ cat /tmp/jobs-out/jobs.csv
		job_id,create_time,update_time,state_raw,tool_id_raw,tool_version,galaxy_version,destination_id,handler,runner_name,user_id,exit_code,copied_from_job_id,imported
		9,2026-11-06T09:00:00.000000Z,2026-11-06T10:00:00.000000Z,ok,upload1,1.1.7,26.2,local,job_handler_0,local,3,0,,f
		10,2026-11-06T11:00:00.000000Z,2026-12-10T13:00:00.000000Z,ok,upload1,1.1.7,26.2,local,job_handler_0,local,3,0,,f
		11,2026-11-07T09:00:00.000000Z,2026-11-07T09:05:00.000000Z,paused,upload1,1.1.7,26.2,local,job_handler_0,local,1,0,,f
		12,2026-11-08T09:00:00.000000Z,2026-11-08T09:01:00.000000Z,skipped,upload1,1.1.7,26.2,local,job_handler_0,local,1,0,,f


		$ cat request.json
		{"selection":{"entity":"jobs","mode":"id_range","lowExclusive":"20","highInclusive":"21"},"components":["jobs","numeric_metrics","job_datasets","dataset_features","dataset_numeric_features"]}

		$ gxadmin galaxy export-job-observations request.json /tmp/datasets-out

		$ ls -l /tmp/datasets-out/
		total 24
		-rw-r--r-- 1 galaxy galaxy  854 Dec 10 23:07 dataset_features.csv
		-rw-r--r-- 1 galaxy galaxy  454 Dec 10 23:07 dataset_numeric_features.csv
		-rw-r--r-- 1 galaxy galaxy  622 Dec 10 23:07 job_datasets.csv
		-rw-r--r-- 1 galaxy galaxy  344 Dec 10 23:07 jobs.csv
		-rw-r--r-- 1 galaxy galaxy 3786 Dec 10 23:07 metadata.json
		-rw-r--r-- 1 galaxy galaxy  527 Dec 10 23:07 numeric_metrics.csv

		$ cat /tmp/datasets-out/job_datasets.csv
		association_type,association_id,job_id,direction,role_raw,dataset_instance_type,dataset_instance_id,dataset_id,dataset_version,resolution_status
		job_to_input_dataset,3,21,input,inputs,hda,11,9,3,resolved
		job_to_input_dataset,4,21,input,inputs1,hda,11,9,3,resolved
		job_to_input_dataset,5,21,input,inputs2,hda,12,10,3,resolved
		job_to_input_dataset,8,21,input,inputs|__adapter_part__,hda,12,10,3,resolved
		job_to_input_library_dataset,1,21,input,reference,ldda,2,9,,resolved
		job_to_output_dataset,13,21,output,out_file1,hda,15,13,,resolved
		job_to_output_dataset,14,21,output,__new_primary_file_out_file1__,hda,15,13,,resolved

		$ cat /tmp/datasets-out/dataset_features.csv
		dataset_instance_type,dataset_instance_id,dataset_id,requested_version,observed_version,version_status,extension,dbkey_values_json,dbkey_status,file_size,total_size,dataset_state,dataset_deleted,dataset_purged,metadata_encoding,metadata_status,source_update_time,job_time_correspondence
		hda,11,9,3,3,matched_current,txt,"[""hg38""]",available,6,6,ok,f,f,json_utf8,available,2026-12-10T22:09:49.255673Z,matched_recorded_version
		hda,12,10,3,3,matched_history,txt,"[""hg38""]",available,5,5,ok,f,f,json_utf8,available,2026-12-10T22:09:49.296926Z,matched_recorded_version
		hda,15,13,,3,not_recorded,txt,"[""hg19"", ""hg38""]",available,11,11,ok,f,f,json_utf8,available,2026-12-10T22:10:37.650248Z,current_observation_only
		ldda,2,9,,,not_recorded,fasta,"[""mm10""]",available,6,6,ok,f,f,json_utf8,available,2026-12-10T22:11:58.156542Z,current_observation_only

		$ cat /tmp/datasets-out/dataset_numeric_features.csv
		dataset_instance_type,dataset_instance_id,requested_version,observed_version,version_status,feature_name,value_raw,unit,value_status
		hda,11,3,3,matched_current,data_lines,1,count,available
		hda,12,3,3,matched_history,data_lines,1,count,available
		hda,15,,3,not_recorded,data_lines,5,count,available
		hda,15,,3,not_recorded,reads,,count,invalid_value
		hda,15,,3,not_recorded,sequences,-1,count,invalid_value
		ldda,2,,,not_recorded,sequences,42,count,available


		$ cat storage.json
		{"selection":{"entity":"storage","mode":"observation"}}

		$ gxadmin galaxy export-job-observations storage.json storage-out/

		$ ls -l storage-out/
		total 8
		-rw-r--r-- 1 galaxy galaxy 3821 Dec 11 19:24 metadata.json
		-rw-r--r-- 1 galaxy galaxy  197 Dec 11 19:24 storage.csv

		$ cat storage-out/storage.csv
		observation_time,known_bytes,included_dataset_count,unknown_size_count,fallback_size_count,scope_exception_count,definition_version
		2026-12-11T19:24:34.826388Z,12595801,18,2,1,1,dataset-storage-v1


		$ gxadmin galaxy export-job-observations 615 625 /tmp/udt-check

		$ ls -l /tmp/udt-check/
		total 12
		-rw-r--r-- 1 galaxy galaxy  590 Dec 15 15:26 jobs.csv
		-rw-r--r-- 1 galaxy galaxy 3933 Dec 15 15:26 metadata.json
		-rw-r--r-- 1 galaxy galaxy 1515 Dec 15 15:26 numeric_metrics.csv

		$ cat /tmp/udt-check/jobs.csv
		job_id,create_time,update_time,state_raw,tool_id_raw,tool_version,galaxy_version,destination_id,handler,runner_name,user_id,exit_code,copied_from_job_id,imported,dynamic_tool_id,dynamic_tool_format
		616,2026-12-15T15:22:15.625143Z,2026-12-15T15:22:27.025394Z,ok,__DATA_FETCH__,0.1.0,26.2,local,job_handler_0,local,1,0,,f,,
		617,2026-12-15T15:22:30.782868Z,2026-12-15T15:22:47.751360Z,ok,kui-udt-probe,0.1.0,26.2,k8s,job_handler_0,k8s,1,0,,f,2,GalaxyUserTool
		618,2026-12-15T15:24:05.403168Z,2026-12-15T15:24:13.647115Z,ok,kui-udt-probe,0.1.0,26.2,k8s,job_handler_0,k8s,1,0,,f,2,GalaxyUserTool
	EOF
	GXADMIN_EXPORT_VERSION=$(version) GXADMIN_OBSERVATION_PROGRAM="$job_observation_program" "$GXADMIN_PYTHON" -c "$job_observation_program" export "$@" || exit $?
}
