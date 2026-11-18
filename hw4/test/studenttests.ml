open Util.Assert
open Oat

(* Run the same source through clang and the supplied HW3 backend. *)
let run_source use_backend source args =
  let ast = Parser.prog Lexer.token (Lexing.from_string source) in
  let ll = Frontend.cmp_prog ast in
  let output = !Util.Platform.output_path in
  let executable = Util.Platform.gen_name output "student_exec" "" in
  let captured = Util.Platform.gen_name output "student_stdout" ".txt" in
  let path =
    if use_backend then begin
      let path = Util.Platform.gen_name output "student" ".s" in
      Driver.write_file path (X86.string_of_prog (Backend.compile_prog ll));
      path
    end else begin
      let path = Util.Platform.gen_name output "student" ".ll" in
      Driver.write_file path (Driver.string_of_ll_ast "student test" ll);
      path
    end
  in
  Util.Platform.link [path; "bin/runtime.c"] executable;
  Driver.run_program_error args executable captured

let cases = [
  "64-bit arithmetic and shifts", {|int program(int argc, string[] argv) {
    print_int(9223372036854775807 + 1);
    print_string("|"); print_int(-8 >> 2);
    print_string("|"); print_int(-8 >>> 2);
    print_string("|"); print_int(~0); return 0;
  }|}, "", "-9223372036854775808|4611686018427387902|-2|-10";

  "all comparison operators", {|int program(int argc, string[] argv) {
    print_bool(-1 < 0); print_bool(-1 <= -1); print_bool(2 > 1);
    print_bool(2 >= 2); print_bool(3 == 3); print_bool(3 != 4);
    print_bool(4 < 3); print_bool(4 <= 3); print_bool(3 > 4);
    print_bool(3 >= 4); print_bool(3 == 4); print_bool(4 != 4);
    return 0;
  }|}, "", "truetruetruetruetruetruefalsefalsefalsefalsefalsefalse0";

  "eager boolean operands", {|global count = 0;
  bool tick() { count = count + 1; return true; }
  int program(int argc, string[] argv) {
    var a = false & tick(); var b = true | tick();
    print_bool(a); print_bool(b); return count;
  }|}, "", "falsetrue2";

  "operand and argument evaluation order", {|global order = 0;
  int tick(int n) { order = order * 10 + n; return n; }
  int sum(int a, int b, int c) { return a + b + c; }
  int program(int argc, string[] argv) {
    var n = tick(1) + tick(2) * tick(3);
    var s = sum(tick(4), tick(5), tick(6));
    print_int(order); print_string("|"); print_int(n); return s;
  }|}, "", "123456|715";

  "recursive forward declarations", {|int even(int n) {
    if (n == 0) { return 1; } else { return odd(n - 1); }
  }
  int odd(int n) {
    if (n == 0) { return 0; } else { return even(n - 1); }
  }
  int program(int argc, string[] argv) { return even(30) + odd(31); }|}, "", "2";

  "eight parameters with mutable reference parameter", {|int f(
    int a, int b, int c, int d, int e, int f, int g, int[] h) {
    a = a + g; h[1] = h[0] + a; h = new int[]{h[1] + b};
    return h[0] + c + d + e + f;
  }
  int program(int argc, string[] argv) {
    var a = new int[]{10, 0}; var n = f(1,2,3,4,5,6,7,a);
    print_int(a[1]); return n;
  }|}, "", "1838";

  "branch scopes and nested early returns", {|global value = 9;
  int f(int n) {
    if (n < 0) { if (n < -2) { return 11; } return 12; }
    else { if (n > 2) { return 13; } }
    return 14;
  }
  int program(int argc, string[] argv) {
    if (true) { var value = 100; print_int(value); }
    else { var value = 200; print_int(value); }
    print_int(value); return f(-3) + f(-1) + f(3) + f(1);
  }|}, "", "100950";

  "loop conditions evaluated repeatedly", {|global calls = 0;
  bool condition(int n) { calls = calls + 1; return n < 4; }
  int program(int argc, string[] argv) {
    var i = 0; while (condition(i)) { i = i + 1; }
    print_int(calls); return i;
  }|}, "", "54";

  "for omissions, sequential initializers and loop scopes", {|global i = 20;
  int program(int argc, string[] argv) {
    var n = 0;
    for (var i = 1, var j = i + 1; i < 4; i = i + 1;) { n = n + i + j; }
    for (; n < 15;) { n = n + 1; }
    for (;;) { if (n == 15) { print_int(i); return n; } }
    return 99;
  }|}, "", "2015";

  "for update has enclosing scope", {|global step = 1;
  int program(int argc, string[] argv) {
    var n = 0;
    for (var i = 0; i < 3; i = i + step;) { var step = 100; n = n + step; }
    print_int(n); return step;
  }|}, "", "3001";

  "alloca hoisting preserves per-iteration initialization", {|int program(int argc, string[] argv) {
    var sum = 0;
    for (var i = 0; i < 4; i = i + 1;) {
      var a = new int[]{i, i + 1}; var local = i * 3;
      sum = sum + a[1] + local;
    }
    return sum;
  }|}, "", "28";

  "global nested arrays, strings, nulls and empty arrays", {|
  global grid = new int[][]{new int[]{}, new int[]{4,5}};
  global words = new string[][]{new string[]{"ab", "cd"}, new string[]{}};
  global empty = new bool[]{};
  global pointer = int[] null;
  global text = string null;
  int program(int argc, string[] argv) {
    pointer = grid[1]; text = words[0][1]; pointer[0] = 7;
    empty = new bool[]{true}; print_string(text); print_bool(empty[0]);
    grid[0] = new int[]{11}; return grid[1][0] + grid[0][0];
  }|}, "", "cdtrue18";

  "bool arrays and reference aliasing", {|global flags = new bool[]{false,true,false,true,false};
  int program(int argc, string[] argv) {
    var b = new bool[5]; var alias = b;
    for (var i = 0; i < 5; i = i + 1;) { b[i] = !flags[i]; }
    alias[2] = false;
    for (var i = 0; i < 5; i = i + 1;) { print_bool(b[i]); }
    return 0;
  }|}, "", "truefalsefalsefalsetrue0";

  "function-returned nested lvalues", {|global matrix = new int[][]{new int[]{1,2},new int[]{3,4}};
  int[][] rows() { return matrix; }
  int[] row(int n) { return rows()[n]; }
  int program(int argc, string[] argv) {
    rows()[0][1] = 9; row(1)[0] = 8;
    var nested = new int[][]{row(0), row(1)}; nested[1][1] = 7;
    return matrix[0][1] + matrix[1][0] + matrix[1][1];
  }|}, "", "24";

  "array literal evaluation order", {|global n = 0;
  int next() { n = n + 1; return n; }
  int program(int argc, string[] argv) {
    var a = new int[][]{new int[]{next(),next()},new int[]{next(),next()}};
    print_int(a[0][0]); print_int(a[0][1]); print_int(a[1][0]); print_int(a[1][1]);
    return n;
  }|}, "", "12344";

  "complex lhs evaluated exactly once", {|global data = new int[]{0,0}; global n = 0;
  int[] array() { n = n + 1; return data; }
  int index() { n = n + 1; return 1; }
  int value() { n = n + 1; return 7; }
  int program(int argc, string[] argv) {
    array()[index()] = value(); print_int(n); return data[1];
  }|}, "", "37";

  "local and global string escaping", {|global text = "A\034B\092C\010";
  int program(int argc, string[] argv) {
    print_string(text); print_string("\"\\\t\n"); print_string("");
    print_int(length_of_string("")); return 0;
  }|}, "", "A\"B\\C\n\"\\\t\n00";

  "string array parameters and runtime conversions", {|int program(int argc, string[] argv) {
    var chars = array_of_string(argv[1]); chars[0] = 90;
    var s = string_cat(string_of_array(chars), string_of_int(argc));
    print_string(s); return length_of_string(s);
  }|}, "abc def", "Zbc34";

  "void return and void fallthrough", {|global n = 0;
  void f(bool b) { if (b) { n = 7; return; } n = 9; }
  void g() { n = n + 1; }
  int program(int argc, string[] argv) { f(true); g(); return n; }|}, "", "8";

  "nested loop early return", {|int find() {
    for (var i = 0; i < 4; i = i + 1;) {
      var j = 0; while (j < 4) { if (i * 4 + j == 10) { return 10; } j = j + 1; }
    }
    return 99;
  }
  int program(int argc, string[] argv) { return find(); }|}, "", "10";
]

(* The expected values come from independent Int64 evaluation. *)
let generated_arithmetic =
  let state = Random.State.make [|131; 4; 2026|] in
  List.init 12 (fun i ->
    let a = Int64.of_int (Random.State.int state 200000 - 100000) in
    let b = Int64.of_int (Random.State.int state 200000 - 100000) in
    let shift = Random.State.int state 63 in
    let expected = Int64.logor
      (Int64.shift_right_logical (Int64.sub (Int64.mul a b) a) shift)
      (Int64.logand (Int64.lognot b) 255L) in
    let source = Printf.sprintf
      "int program(int argc, string[] argv) { print_int((((%Ld * %Ld) - %Ld) >> %d) [|] ((~%Ld) [&] 255)); return 0; }"
      a b a shift b in
    Printf.sprintf "generated arithmetic %02d" i, source, "", Int64.to_string expected ^ "0")

let backend_tests backend cases = List.map (fun (name, source, args, expected) ->
  name, assert_eqfs (fun () -> run_source backend source args) expected
) cases

(* Exhaust every pair of binary precedences and equal-precedence associativity. *)
let precedence_tests =
  let open Ast in
  let operators = [Add; Sub; Mul; Eq; Neq; Lt; Lte; Gt; Gte;
                   And; Or; IAnd; IOr; Shl; Shr; Sar] in
  let a, b, c = no_loc (Id "a"), no_loc (Id "b"), no_loc (Id "c") in
  List.concat (List.map (fun left -> List.map (fun right ->
    let source = Printf.sprintf "a %s b %s c"
      (Astlib.string_of_binop left) (Astlib.string_of_binop right) in
    let expected =
      if Astlib.prec_of_binop left >= Astlib.prec_of_binop right then
        no_loc (Bop (right, no_loc (Bop (left, a, b)), c))
      else no_loc (Bop (left, a, no_loc (Bop (right, b, c)))) in
    source, Gradedtests.exp_test source expected
  ) operators) operators)

let provided_tests : suite = [
  Test ("all binary precedence and associativity pairs", precedence_tests);
  Test ("student clang edge cases", backend_tests false (cases @ generated_arithmetic));
  Test ("student HW3 backend edge cases", backend_tests true (cases @ generated_arithmetic));
  Test ("provided programs with HW3 backend",
    List.map (fun (path, args, expected) ->
      path ^ " args: " ^ args,
      assert_eqfs (fun () -> run_source true (Driver.read_file path) args) expected
    ) (Gradedtests.easiest_tests @ Gradedtests.globals_tests @ Gradedtests.path_tests
       @ Gradedtests.easy_tests @ Gradedtests.medium_tests @ Gradedtests.hard_tests
       @ Gradedtests.old_student_tests));
  Test ("public CRC repair test with both backends",
    List.map (fun backend ->
      (if backend then "HW3" else "clang"),
      assert_eqfs (fun () -> run_source backend
        (Driver.read_file "hw4programs/crc_repair.oat") "")
        "CRC repair: Oat-v1!|74|47|7347180730"
    ) [false; true]);
]
