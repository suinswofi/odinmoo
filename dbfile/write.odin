package dbfile

// DB file writing, ported from db_file.c's write_db_file() and friends -- the write side
// Phase 1 didn't need yet (structural load/validation only), needed now for Phase 8's
// checkpoint support. Mirrors read.odin's format exactly, field for field, so a written
// file reads back identically (round-trip is the actual validation in db_test.odin).

import "../values"
import "core:fmt"
import "core:os"
import "core:strings"

Writer :: struct {
	b: strings.Builder,
}

writer_make :: proc() -> Writer {
	return Writer{b = strings.builder_make()}
}

writer_destroy :: proc(w: ^Writer) {
	strings.builder_destroy(&w.b)
}

write_num :: proc(w: ^Writer, n: int) {
	fmt.sbprintfln(&w.b, "%d", n)
}

write_objid :: proc(w: ^Writer, o: values.Objid) {
	fmt.sbprintfln(&w.b, "%d", o)
}

write_float :: proc(w: ^Writer, f: f64) {
	strings.write_string(&w.b, values.format_float_db(f, context.temp_allocator))
	strings.write_byte(&w.b, '\n')
}

// write_string ports dbio_write_string(): one line of text, as-is (embedded newlines would
// corrupt the format -- same assumption the original makes about MOO strings never
// containing a raw newline in practice, since the lexer/string literals can't produce one).
write_string :: proc(w: ^Writer, s: string) {
	strings.write_string(&w.b, s)
	strings.write_byte(&w.b, '\n')
}

write_var :: proc(w: ^Writer, v: values.Var) {
	write_num(w, int(v.type))
	#partial switch v.type {
	case .Clear, .None:
	// no payload
	case .Str:
		write_string(w, v.data.str.s)
	case .Obj:
		write_num(w, int(v.data.obj))
	case .Err:
		write_num(w, int(v.data.err))
	case .Int:
		write_num(w, int(v.data.num))
	case .Catch, .Finally:
		write_num(w, int(v.data.num))
	case .Float:
		write_float(w, v.data.fnum)
	case .List:
		items := v.data.list.items
		write_num(w, len(items))
		for item in items {
			write_var(w, item)
		}
	}
}

write_program_text :: proc(w: ^Writer, src: string) {
	strings.write_string(&w.b, src)
	if len(src) > 0 && src[len(src) - 1] != '\n' {
		strings.write_byte(&w.b, '\n')
	}
	strings.write_string(&w.b, ".\n")
}

write_verbdef :: proc(w: ^Writer, v: Verbdef) {
	write_string(w, v.name)
	write_objid(w, v.owner)
	write_num(w, v.perms)
	write_num(w, v.prep)
}

write_propdef :: proc(w: ^Writer, p: Propdef) {
	write_string(w, p.name)
}

write_propval :: proc(w: ^Writer, p: Propval) {
	write_var(w, p.value)
	write_objid(w, p.owner)
	write_num(w, p.perms)
}

write_object :: proc(w: ^Writer, obj: ^Object) {
	if obj.recycled {
		fmt.sbprintfln(&w.b, "#%d recycled", obj.id)
		return
	}
	fmt.sbprintfln(&w.b, "#%d", obj.id)
	write_string(w, obj.name)
	write_string(w, "") // placeholder for the old handles string, matches the original
	write_num(w, obj.flags)
	write_objid(w, obj.owner)
	write_objid(w, obj.location)
	write_objid(w, obj.contents)
	write_objid(w, obj.next)
	write_objid(w, obj.parent)
	write_objid(w, obj.child)
	write_objid(w, obj.sibling)

	write_num(w, len(obj.verbdefs))
	for vd in obj.verbdefs {
		write_verbdef(w, vd)
	}

	write_num(w, len(obj.propdefs))
	for pd in obj.propdefs {
		write_propdef(w, pd)
	}

	write_num(w, len(obj.propvals))
	for pv in obj.propvals {
		write_propval(w, pv)
	}
}

// save_database writes a full checkpoint, in the same section order read_database expects:
// header, counts, users, objects (with recycled holes), verb programs (as a second pass, so
// object records don't have to interleave with variable-length source text), task queue
// trailer, active connections trailer.
save_database :: proc(db: ^Database, path: string) -> bool {
	data := save_database_bytes(db)
	defer delete(data)
	werr := os.write_entire_file(path, data)
	return werr == nil
}

// save_database_bytes serializes the whole database to an owned byte slice without touching
// the filesystem -- the checkpointing path serializes under the scheduler's big lock (fast,
// memory-speed) and hands the immutable buffer to a background thread for the actual disk
// write (slow), so the lock is never held across file I/O. See server/checkpoint.odin.
save_database_bytes :: proc(db: ^Database) -> []byte {
	w := writer_make()
	defer writer_destroy(&w)

	fmt.sbprintfln(&w.b, "** LambdaMOO Database, Format Version %d **", db.version)

	nprogs := 0
	// Seeded from db.max_oid -- the highest id ever ASSIGNED -- not just from the ids still
	// live, and that distinction is the whole reason `#N recycled` records exist in the
	// format. Recomputing the ceiling from db.objects alone silently dropped every hole above
	// the last surviving object, so a checkpoint written after recycling the top object came
	// back with a LOWER max_object() and create() handed that number straight out again.
	// (Reproduced: recycle #97, max_object() is #97 in memory and #96 after save+reload, and
	// the next create() returns #97.) The Programmer's Manual is explicit -- "no object number
	// is ever reused, even if the object with that number is recycled" -- and the reason is
	// that any `#97` still stored in a property would otherwise start naming an unrelated new
	// object. The live scan below still runs, so a hand-built Database whose max_oid was never
	// maintained is covered too.
	max_oid := db.max_oid
	for oid, obj in db.objects {
		if oid > max_oid {
			max_oid = oid
		}
		for vd in obj.verbdefs {
			if vd.has_program {
				nprogs += 1
			}
		}
	}

	// The player list is DERIVED from the live objects, not copied from db.users. db.users is
	// only ever filled in at load and never maintained afterwards -- set_player_flag(),
	// recycle() and renumber() all change who is a player without touching it -- so writing it
	// back verbatim records whoever were players when the database was last LOADED. A player
	// created during this run would be missing from every checkpoint the server writes, which
	// matters precisely because these files are meant to be readable by the real LambdaMOO,
	// where that list IS the authoritative all_users set. Recomputing costs one pass over a map
	// we are already walking.
	users := make([dynamic]values.Objid, 0, len(db.users))
	defer delete(users)
	for i in values.Objid(0) ..= max_oid {
		if obj, ok := db.objects[i]; ok && (obj.flags & (1 << USER_FLAG_BIT)) != 0 {
			append(&users, i)
		}
	}

	write_num(&w, int(max_oid) + 1)
	write_num(&w, nprogs)
	write_num(&w, 0) // historical "dummy" field, matches the original
	write_num(&w, len(users))
	for u in users {
		write_objid(&w, u)
	}

	for i in values.Objid(0) ..= max_oid {
		obj, ok := db.objects[i]
		if !ok {
			fmt.sbprintfln(&w.b, "#%d recycled", i)
			continue
		}
		write_object(&w, obj)
	}

	for i in values.Objid(0) ..= max_oid {
		obj, ok := db.objects[i]
		if !ok {
			continue
		}
		for vd, vnum in obj.verbdefs {
			if !vd.has_program {
				continue
			}
			fmt.sbprintfln(&w.b, "#%d:%d", i, vnum)
			write_program_text(&w, vd.program_source)
		}
	}

	// Task queue trailer: the server's checkpoint path swaps a live snapshot of the
	// scheduler's queued forks into db.forked_tasks around this call, so here we write
	// whatever is in the database's trailer (the live queue for a server checkpoint, or the
	// loaded records for a plain dbfile round-trip). Suspended tasks cannot be snapshotted
	// from native thread stacks, so suspended_task_count stays at its loaded value (zero).
	write_string(&w, "0 clocks")
	fmt.sbprintfln(&w.b, "%d queued tasks", len(db.forked_tasks))
	for ft in db.forked_tasks {
		fmt.sbprintfln(&w.b, "0 %d %d %d", ft.first_lineno, ft.start_time, ft.task_id)
		dummy := values.int_val(-111)
		write_var(&w, dummy)
		fmt.sbprintfln(&w.b, "%d -7 -8 %d -9 %d %d -10 %d", ft.this, ft.player, ft.progr, ft.vloc, ft.debug)
		write_string(&w, "") // argstr
		write_string(&w, "") // dobjstr
		write_string(&w, "") // iobjstr
		write_string(&w, "") // prepstr
		write_string(&w, ft.verb)
		write_string(&w, ft.verbname)
		fmt.sbprintfln(&w.b, "%d variables", len(ft.var_names))
		for name, i in ft.var_names {
			write_string(&w, name)
			write_var(&w, ft.var_values[i])
		}
		write_program_text(&w, ft.program_source)
	}
	fmt.sbprintfln(&w.b, "%d suspended tasks", db.suspended_task_count)

	if len(db.connections) > 0 {
		fmt.sbprintfln(&w.b, "%d active connections with listeners", len(db.connections))
		for c in db.connections {
			fmt.sbprintfln(&w.b, "%d %d", c.who, c.listener)
		}
	} else {
		write_string(&w, "0 active connections with listeners")
	}

	out := make([]byte, len(w.b.buf))
	copy(out, w.b.buf[:])
	return out
}
