module mach

import os
import target
import vssa.optimize
import vssa.ssa

// read_corpus_file reads one golden input from the shared testdata dir.
fn read_corpus_file(name string) string {
	return os.read_file(os.join_path(@VMODROOT, 'testdata', name)) or {
		panic('cannot read corpus file ${name}: ${err.msg()}')
	}
}

fn test_isel_golden_simple_add() {
	mut m := ssa.Module.new()
	i32_t := m.type_store.get_int(32)
	fid := m.new_function('add1', i32_t)
	a := m.add_value(.argument, i32_t, 'x', 0)
	b := m.add_value(.argument, i32_t, 'y', 1)
	m.func_add_param(fid, a)
	m.func_add_param(fid, b)
	entry := m.add_block(fid, 'entry')
	s := m.add_instr(.add, entry, i32_t, [a, b])
	m.add_instr(.ret, entry, i32_t, [s])
	t := target.parse_triple('amd64-linux-gnu')!
	mm := select_machine(m, t)!
	text := mach_to_text(mm)
	expected := 'machine amd64-linux-gnu\n' + 'func \$add1 :\n' + '@b0 :\n' +
		'  %v1 = mov rdi\n' + '  %v2 = mov rsi\n' + '  %v0 = mov %v1\n' +
		'  %v0 = add %v0, %v2\n' + '  rax = mov %v0\n' + '  ret\n'
	assert text == expected
}

fn test_isel_golden_simple_add_arm64() {
	mut m := ssa.Module.new()
	i32_t := m.type_store.get_int(32)
	fid := m.new_function('add1', i32_t)
	a := m.add_value(.argument, i32_t, 'x', 0)
	b := m.add_value(.argument, i32_t, 'y', 1)
	m.func_add_param(fid, a)
	m.func_add_param(fid, b)
	entry := m.add_block(fid, 'entry')
	s := m.add_instr(.add, entry, i32_t, [a, b])
	m.add_instr(.ret, entry, i32_t, [s])
	t := target.parse_triple('aarch64-linux-gnu')!
	mm := select_machine(m, t)!
	text := mach_to_text(mm)
	expected := 'machine arm64-linux-gnu\n' + 'func \$add1 :\n' + '@b0 :\n' +
		'  %v1 = mov x0\n' + '  %v2 = mov x1\n' + '  %v0 = mov %v1\n' +
		'  %v0 = add %v0, %v2\n' + '  x0 = mov %v0\n' + '  ret\n'
	assert text == expected
}

fn test_isel_smoke_corpus_end_to_end() {
	src := read_corpus_file('smoke.vir')
	mut m := ssa.module_from_text(src)!
	optimize.optimize(mut m)
	assert optimize.verify(m).len == 0
	for triple in ['amd64-linux-gnu', 'amd64-windows-msvc', 'aarch64-linux-gnu'] {
		t := target.parse_triple(triple)!
		mm := select_machine(m, t)!
		text := mach_to_text(mm)
		assert text.contains('func \$main :')
		assert text.contains('jcc')
		assert !text.contains('phi ')
		mm2 := select_machine(m, t)!
		assert mach_to_text(mm2) == text
	}
}

fn test_isel_rejects_phi() {
	mut m := ssa.Module.new()
	i32_t := m.type_store.get_int(32)
	fid := m.new_function('f', i32_t)
	entry := m.add_block(fid, 'entry')
	zero := m.get_or_add_const(i32_t, '0')
	phi := m.add_instr(.phi, entry, i32_t, [zero, ssa.ValueID(entry)])
	m.add_instr(.ret, entry, i32_t, [phi])
	t := target.parse_triple('amd64-linux-gnu')!
	select_amd64(m, t) or {
		assert err.msg().contains('phi')
		return
	}
	assert false, 'expected phi rejection'
}

fn test_isel_rejects_wrong_arch() {
	mut m := ssa.Module.new()
	t := target.parse_triple('mips-linux-gnu') or {
		assert err.msg().contains('unsupported arch')
		return
	}
	select_machine(m, t) or {
		assert err.msg().contains('mips')
		return
	}
	assert false, 'expected arch rejection'
}

// build_multiuse_bool builds: entry computes c = a < b; br c -> then/else;
// then returns c itself. The comparison value has two SSA users (the br and
// the ret), so the branch-fusion pass must NOT remove its setcc.
fn build_multiuse_bool() &ssa.Module {
	mut m := ssa.Module.new()
	i32_t := m.type_store.get_int(32)
	fid := m.new_function('f', i32_t)
	a := m.add_value(.argument, i32_t, 'a', 0)
	b := m.add_value(.argument, i32_t, 'b', 1)
	m.func_add_param(fid, a)
	m.func_add_param(fid, b)
	entry := m.add_block(fid, 'entry')
	then_b := m.add_block(fid, 'then')
	else_b := m.add_block(fid, 'else')
	c := m.add_instr(.lt, entry, i32_t, [a, b])
	m.add_instr(.br, entry, ssa.TypeID(0), [c, ssa.ValueID(then_b), ssa.ValueID(else_b)])
	m.add_instr(.ret, then_b, i32_t, [c])
	m.add_instr(.ret, else_b, i32_t, [a])
	return m
}

// test_isel_fusion_preserves_multiuse_bool pins the single-use guard: a
// comparison feeding both a branch and a return must keep its setcc, because
// fusing would leave the second use reading an undefined register.
fn test_isel_fusion_preserves_multiuse_bool() {
	mut m := build_multiuse_bool()
	cval := m.values[3] // the lt result; 3 = after two args and the instruction
	assert cval.kind == .instruction
	assert cval.uses.len == 2, 'expected two users for the boolean'
	t := target.parse_triple('amd64-linux-gnu')!
	mm := select_machine(m, t)!
	text := mach_to_text(mm)
	// The cmp;setcc;cmp; jcc round-trip must survive for a multi-use bool.
	assert text.contains('setcc'), 'fusion removed a multi-use boolean'
	assert text.contains('cmp'), 'expected a comparison'
}

// test_isel_fusion_fires_single_use pins the other side: a single-use
// comparison branch fuses away its setcc (the perf win this pass exists for).
fn test_isel_fusion_fires_single_use() {
	mut m := ssa.Module.new()
	i32_t := m.type_store.get_int(32)
	fid := m.new_function('g', i32_t)
	a := m.add_value(.argument, i32_t, 'a', 0)
	b := m.add_value(.argument, i32_t, 'b', 1)
	m.func_add_param(fid, a)
	m.func_add_param(fid, b)
	entry := m.add_block(fid, 'entry')
	then_b := m.add_block(fid, 'then')
	else_b := m.add_block(fid, 'else')
	c := m.add_instr(.lt, entry, i32_t, [a, b])
	m.add_instr(.br, entry, ssa.TypeID(0), [c, ssa.ValueID(then_b), ssa.ValueID(else_b)])
	m.add_instr(.ret, then_b, i32_t, [a])
	m.add_instr(.ret, else_b, i32_t, [b])
	assert m.values[3].uses.len == 1, 'expected one user for the boolean'
	t := target.parse_triple('amd64-linux-gnu')!
	mm := select_machine(m, t)!
	text := mach_to_text(mm)
	assert !text.contains('setcc'), 'single-use comparison did not fuse'
	assert text.contains('jcc'), 'expected a conditional jump'
}
