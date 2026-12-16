package dbfile

// LambdaMOO .db text-format structures and top-level orchestration, ported from
// src/db_file.c's read_db_file() / write_db_file(), src/db_private.h's Object/Verbdef/
// Propdef/Pval structs, and src/version.h's DB_Version enum.
//
// Verb program bodies are kept as raw MOO source text at this stage (Verbdef.program_source)
// -- compiling them is Phase 2's job (the compiler package doesn't exist yet). Structurally
// this package is already faithful to the full on-disk format, including the forked-task
// queue and active-connections trailers that real checkpoints carry.

import "../values"
import "core:strings"

// Name_Intern dedupes structural identifier strings (object/verb/property names) loaded
// from the DB. In the C original, str_intern.c is used for *both* these structural names
// and genuine STR-typed Var payloads (dbio_read_string_intern() is called from both
// read_object()'s `o->name = ...` and dbio_read_var()'s TYPE_STR case) via one shared pool.
// Re-engineered here into two pools instead of one: names are plain, never-refcounted
// strings owned by the Database for its whole lifetime (there's no reason to pay for
// refcount bookkeeping on a string nothing ever partially releases), while genuine Var
// payloads go through values.Intern_Table, which does need refcounting since individual
// property/variable values really do get replaced and freed independently at runtime.
Name_Intern :: struct {
	entries: map[string]string,
}

name_intern_init :: proc() -> Name_Intern {
	return Name_Intern{entries = make(map[string]string)}
}

name_intern_destroy :: proc(t: ^Name_Intern) {
	for _, s in t.entries {
		delete(s)
	}
	delete(t.entries)
}

intern_name :: proc(t: ^Name_Intern, s: string) -> string {
	if existing, ok := t.entries[s]; ok {
		return existing
	}
	owned := strings.clone(s)
	t.entries[owned] = owned
	return owned
}

// DB_Version ordinals are DB-accessible knowledge (stored as a raw integer in the file
// header) -- must match version.h's enum order exactly.
DBV_Prehistory :: 0
DBV_Exceptions :: 1
DBV_BreakCont :: 2
DBV_Float :: 3
DBV_BFBugFixed :: 4
Num_DB_Versions :: 5
Current_DB_Version :: Num_DB_Versions - 1

check_db_version :: proc(v: int) -> bool {
	return v >= DBV_Prehistory && v < Num_DB_Versions
}

Verbdef :: struct {
	name:           string,
	owner:          values.Objid,
	perms:          int,
	prep:           int,
	program_source: string, // raw MOO source, attached in the second pass; "" until then
	has_program:    bool,
}

Propdef :: struct {
	name: string,
}

Propval :: struct {
	value: values.Var,
	owner: values.Objid,
	perms: int,
}

// USER_FLAG_BIT is db.h's FLAG_USER bit position within Object.flags. objdb owns the full
// Object_Flag enum, but `flags` is a raw int in the on-disk record, and the writer needs this
// one bit to recompute the player list (see write.odin) -- which is on-disk-format knowledge,
// and so belongs here rather than being a reason for dbfile to depend on objdb.
USER_FLAG_BIT :: 0

Object :: struct {
	id:       values.Objid,
	recycled: bool, // matches a "#<oid> recycled" record -- a hole left by a destroyed object
	name:     string,
	flags:    int,
	owner:    values.Objid,
	location: values.Objid,
	contents: values.Objid,
	next:     values.Objid, // sibling-in-contents-list link (see db_private.h)
	parent:   values.Objid,
	child:    values.Objid,
	sibling:  values.Objid,
	verbdefs: [dynamic]Verbdef,
	propdefs: [dynamic]Propdef,
	propvals: [dynamic]Propval,

	// In-memory HINTS for objdb's list splices (objdb/link_lists.odin), never written to disk:
	// the last object in this one's child/contents list, and the object before this one in its
	// own sibling/contents list. They make appending to and removing from those singly-linked
	// lists O(1) instead of a walk. Being hints, they are allowed to be wrong -- including the
	// zero value, and anything a test or the loader never set -- because every use checks one
	// against the links themselves first and falls back to the walk when it doesn't hold.
	last_child:   values.Objid,
	prev_sibling: values.Objid,
	last_content: values.Objid,
	prev_content: values.Objid,
}

// Forked_Task_Record is a queued (not-yet-run) `fork` task pulled from a checkpoint,
// ported from tasks.c's write_forked_task()/read_task_queue(). Kept as raw parsed fields;
// resuming it into a live task is a Phase 6 (task scheduler) concern.
Forked_Task_Record :: struct {
	first_lineno: int,
	start_time:   int,
	task_id:      int,
	this:         values.Objid,
	player:       values.Objid,
	progr:        values.Objid,
	vloc:         values.Objid,
	debug:        int,
	verb:         string,
	verbname:     string,
	var_names:    []string,
	var_values:   []values.Var,
	program_source: string,
}

Connection_Record :: struct {
	who:      values.Objid,
	listener: values.Objid,
}

Database :: struct {
	version:            int,
	objects:            map[values.Objid]^Object, // valid (non-recycled) objects only
	max_oid:            values.Objid,
	users:              []values.Objid,
	forked_tasks:       [dynamic]Forked_Task_Record,
	suspended_task_count: int, // parsed but not decoded -- see load.odin's note
	connections:        [dynamic]Connection_Record,
	str_intern:         values.Intern_Table, // genuine STR Var payloads
	name_intern:        Name_Intern,          // structural names (objects/verbs/props)
	// objdb's callable-verb lookup cache (objdb/verb.odin), keyed by start object + folded
	// verb name, keys owned. In-memory only; lives here because every lookup takes the
	// Database, and it must die with it.
	verb_cache:         map[string]Verb_Cache_Entry,
	// objdb's players() result, shared by reference until player status can have changed
	// (objdb/player_security.odin); a .None Var when it has to be recomputed.
	players_cache:      values.Var,
}

// Verb_Cache_Entry is one cached find_callable_verb result, negative results included.
Verb_Cache_Entry :: struct {
	definer: values.Objid,
	index:   int,
	found:   bool,
}

// forked_task_destroy releases one queued-task record's owned pieces. Exported so the server
// can consume and free records loaded from the checkpoint trailer after scheduling them.
forked_task_destroy :: proc(ft: ^Forked_Task_Record) {
	delete(ft.var_names)
	for v in ft.var_values {
		values.free_var(v)
	}
	delete(ft.var_values)
	delete(ft.program_source)
	ft^ = {}
}

database_destroy :: proc(db: ^Database) {
	for k in db.verb_cache {
		delete(k)
	}
	delete(db.verb_cache)
	values.free_var(db.players_cache)
	values.intern_table_destroy(&db.str_intern)
	name_intern_destroy(&db.name_intern)
	for _, obj in db.objects {
		for v in obj.verbdefs {
			delete(v.program_source)
		}
		delete(obj.verbdefs)
		delete(obj.propdefs)
		for pv in obj.propvals {
			values.free_var(pv.value)
		}
		delete(obj.propvals)
		free(obj)
	}
	delete(db.objects)
	delete(db.users)
	for i in 0 ..< len(db.forked_tasks) {
		forked_task_destroy(&db.forked_tasks[i])
	}
	delete(db.forked_tasks)
	delete(db.connections)
}
