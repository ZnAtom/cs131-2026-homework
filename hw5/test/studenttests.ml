open Testlib
open Util.Assert
open X86
open Ll
module Driver = Oat.Driver
module Backend = Oat.Backend
module Typechecker = Oat.Typechecker
module Frontend = Oat.Frontend
module Tctxt = Oat.Tctxt
module Ast = Oat.Ast
open Backend
open Driver

(* Use this file to create additional test cases here to help you   *)
(* debug your comiplper                                             *)

let field name ty = Ast.{ fieldName = name; ftyp = ty }
let node = Ast.no_loc
let int_exp = node (Ast.CInt 0L)
let struct_decl name fields = node (name, fields) |> fun d -> Ast.Gtdecl d
let global_decl name init = Ast.Gvdecl (node Ast.{ name; init })
let function_decl ?(args=[]) ?(ret=Ast.RetVoid) name body =
  Ast.Gfdecl (node Ast.{ fname = name; frtyp = ret; args; body })

let expect_type_error f () =
  try f (); failwith "expected TypeError"
  with Typechecker.TypeError _ -> ()

let check_program p () = Typechecker.typecheck_program p
let reject_program p = expect_type_error (check_program p)

let exec_oat_string (src : string) (args : string) : string =
  let output_path = !Util.Platform.output_path in
  let dot_ll_file = Util.Platform.gen_name output_path "student_test" ".ll" in
  let dot_s_file = Util.Platform.gen_name output_path "student_test" ".s" in
  let exec_file = Util.Platform.gen_name output_path "student_exec" "" in
  let tmp_file = Util.Platform.gen_name output_path "student_tmp" ".txt" in
  let oat_ast = Oat.Parser.prog Oat.Lexer.token (Lexing.from_string src) in
  Typechecker.typecheck_program oat_ast;
  let ll_ast = Frontend.cmp_prog oat_ast in
  let ll_str = Driver.string_of_ll_ast "student_inline.oat" ll_ast in
  Driver.write_file dot_ll_file ll_str;
  (* Also verify strict LLVM IR well-typedness via clang before running Backend *)
  Util.Platform.clang_compile dot_ll_file dot_s_file;
  let asm_ast = Backend.compile_prog ll_ast in
  let asm_str = X86.string_of_prog asm_ast in
  Driver.write_file dot_s_file asm_str;
  Util.Platform.link [dot_s_file; "bin/runtime.c"] exec_file;
  let result = Driver.run_program args exec_file tmp_file in
  Util.Platform.sh
    (Printf.sprintf "rm -f %s %s %s %s" dot_ll_file dot_s_file exec_file tmp_file)
    Util.Platform.ignore_error;
  result

let base_ext_ctxt =
  Typechecker.create_struct_ctxt [
    struct_decl "Base" [field "x" Ast.TInt];
    struct_decl "Ext" [field "x" Ast.TInt; field "y" Ast.TBool]
  ]

(* Two required unit tests for a single typechecking rule (SUB_SUBR_FUNT):
   one positive derivation and one negative derivation. *)
let submitted_unit_tests = [
  "sub_subr_funt: (Base) -> Ext <: (Ext) -> Base", (fun () ->
    let t_sub = Ast.TRef (Ast.RFun ([Ast.TRef (Ast.RStruct "Base")],
                                    Ast.RetVal (Ast.TRef (Ast.RStruct "Ext")))) in
    let t_sup = Ast.TRef (Ast.RFun ([Ast.TRef (Ast.RStruct "Ext")],
                                    Ast.RetVal (Ast.TRef (Ast.RStruct "Base")))) in
    if Typechecker.subtype base_ext_ctxt t_sub t_sup then ()
    else failwith "expected (Base) -> Ext <: (Ext) -> Base to succeed")
; ("no sub_subr_funt: (Ext) -> Base </: (Base) -> Base", (fun () ->
    let t1 = Ast.TRef (Ast.RFun ([Ast.TRef (Ast.RStruct "Ext")],
                                 Ast.RetVal (Ast.TRef (Ast.RStruct "Base")))) in
    let t2 = Ast.TRef (Ast.RFun ([Ast.TRef (Ast.RStruct "Base")],
                                 Ast.RetVal (Ast.TRef (Ast.RStruct "Base")))) in
    if Typechecker.subtype base_ext_ctxt t1 t2 then
      failwith "expected (Ext) -> Base </: (Base) -> Base"
    else ())
  )
]

let extra_hw5_program_tests = [
  ("hw5programs/initarr1.oat", "", "1");
  ("hw5programs/initarr2.oat", "", "2");
  ("hw5programs/length2.oat", "", "3");
  ("hw5programs/field_overlap.oat", "", "10");
  ("hw5programs/for_scope.oat", "", "200");
  ("hw5programs/global_initializer_aliases.oat", "", "7:7:3:7:42:42:9:9:2:2:ok0");
  ("hw5programs/tc_correct_global_fptr_scope.oat", "", "7");
]

let submitted_complex_tests = [
  ("hw5programs/pipeline_dispatch.oat", "oat v2", "null_ok:21:5:11:-48:85");
]

let student_local_tests : suite = [
  Test ("submitted inference rule unit tests (SUB_SUBR_FUNT)", submitted_unit_tests);
  Test ("submitted complex oat program", executed_oat_file submitted_complex_tests);
  Test ("extra hw5programs execution tests", executed_oat_file extra_hw5_program_tests);
  Test ("frontend and typechecker integration tests", [
    "mutable global fptr variable assignment allowed", (fun () ->
      let res = exec_oat_string {|
        int add(int x, int y) { return x + y; }
        int sub(int x, int y) { return x - y; }
        global fp = add;
        int program(int argc, string[] argv) {
          var a = fp(10, 3);
          fp = sub;
          return a + fp(10, 3);
        }
      |} "" in
      if res <> "20" then failwith ("expected 20, got " ^ res));
    "new_arr_init zero length and side-effecting size evaluated once", (fun () ->
      let res = exec_oat_string {|
        global calls = 0;
        int get_len() {
          calls = calls + 1;
          return 3;
        }
        int zero_len() {
          calls = calls + 10;
          return 0;
        }
        int program(int argc, string[] argv) {
          var z = new int[zero_len()]{i -> 99};
          var a = new int[get_len()]{i -> i * 10 + 1};
          return length(z) + length(a) + calls + a[2];
        }
      |} "" in
      if res <> "35" then failwith ("expected 35, got " ^ res));
    "new_arr_init nested 2d array and subtype elements", (fun () ->
      let res = exec_oat_string {|
        struct A { int x }
        struct B { int x; int y }
        int program(int argc, string[] argv) {
          var arr = new A?[2]{i -> new B { y = i + 5; x = i * 3 }};
          var sum = 0;
          for (var i = 0; i < length(arr); i = i + 1;) {
            if? (A a = arr[i]) {
              sum = sum + a.x;
            }
          }
          return sum;
        }
      |} "" in
      if res <> "3" then failwith ("expected 3, got " ^ res));
    "ifq variable mutability and outer shadowing", (fun () ->
      let res = exec_oat_string {|
        int program(int argc, string[] argv) {
          var x = 100;
          var opt = string null;
          opt = "hi";
          if? (string x = opt) {
            x = "world";
            print_string(x);
          }
          return x;
        }
      |} "" in
      if res <> "world100" then failwith ("expected world100, got " ^ res));
    "global struct reordered, subtyped field, and subtyped fptr field", (fun () ->
      let res = exec_oat_string {|
        struct A { int x }
        struct B { int x; int y }
        struct Holder {
          A? item;
          (B) -> A? fn
        }
        B make_b(A a) { return new B { y = 9; x = a.x + 4 }; }
        global h = new Holder { fn = make_b; item = new B { y = 2; x = 10 } };
        int program(int argc, string[] argv) {
          var total = 0;
          if? (A a = h.item) {
            if? (A r = h.fn(new B { x = a.x; y = 1 })) {
              total = r.x;
            }
          }
          return total;
        }
      |} "" in
      if res <> "14" then failwith ("expected 14, got " ^ res));
    "negative array index triggers runtime bounds check", (fun () ->
      let res = exec_oat_string {|
        int program(int argc, string[] argv) {
          var a = new int[]{1, 2, 3};
          return a[-1];
        }
      |} "" in
      if res <> "Out of bounds index -1 for array length 31" then
        failwith ("unexpected OOB output: " ^ res));
  ]);
  Test ("typechecker context and return regressions", [
    "struct width uses the source prefix", (fun () ->
      let c = Typechecker.create_struct_ctxt [
        struct_decl "Small" [field "x" Ast.TInt];
        struct_decl "Large" [field "x" Ast.TInt; field "y" Ast.TBool]
      ] in
      if not (Typechecker.subtype_ref c (Ast.RStruct "Large") (Ast.RStruct "Small"))
         || Typechecker.subtype_ref c (Ast.RStruct "Small") (Ast.RStruct "Large")
      then failwith "incorrect struct width subtyping");
    "mutually recursive structs", check_program [
      struct_decl "A" [field "b" (Ast.TNullRef (Ast.RStruct "B"))];
      struct_decl "B" [field "a" (Ast.TNullRef (Ast.RStruct "A"))]
    ];
    "duplicate structs", reject_program [struct_decl "A" []; struct_decl "A" []];
    "duplicate fields", reject_program [
      struct_decl "A" [field "x" Ast.TInt; field "x" Ast.TBool]
    ];
    "undefined field type", reject_program [
      struct_decl "A" [field "x" (Ast.TRef (Ast.RStruct "Missing"))]
    ];
    "forward function and earlier global references", check_program [
      global_decl "first" (node (Ast.Id "later"));
      global_decl "second" (node (Ast.Id "first"));
      function_decl "later" [node (Ast.Ret None)]
    ];
    "forward global reference", reject_program [
      global_decl "first" (node (Ast.Id "second")); global_decl "second" int_exp
    ];
    "duplicate globals", reject_program [global_decl "x" int_exp; global_decl "x" int_exp];
    "global conflicts with later function", reject_program [
      global_decl "f" int_exp; function_decl "f" [node (Ast.Ret None)]
    ];
    "mutable global fptr variable assignment accepted by typechecker", (fun () ->
      let f_ty = Ast.TRef (Ast.RFun ([Ast.TInt], Ast.RetVal Ast.TInt)) in
      check_program [
        function_decl ~args:[Ast.TInt, "x"] ~ret:(Ast.RetVal Ast.TInt) "inc"
          [node (Ast.Ret (Some (node (Ast.Id "x"))))];
        function_decl ~args:[Ast.TInt, "x"] ~ret:(Ast.RetVal Ast.TInt) "dec"
          [node (Ast.Ret (Some (node (Ast.Id "x"))))];
        global_decl "fp" (node (Ast.Id "inc"));
        function_decl ~args:[f_ty, "dummy"] ~ret:(Ast.RetVal Ast.TInt) "program" [
          node (Ast.Assn (node (Ast.Id "fp"), node (Ast.Id "dec")));
          node (Ast.Ret (Some (node (Ast.Call (node (Ast.Id "fp"), [int_exp])))))
        ]
      ] ());
    "global function id assignment rejected", reject_program [
      function_decl "f" [node (Ast.Ret None)];
      function_decl "g" [node (Ast.Ret None)];
      function_decl "program" [
        node (Ast.Assn (node (Ast.Id "f"), node (Ast.Id "g")));
        node (Ast.Ret None)
      ]
    ];
    "builtin function redeclaration", reject_program [
      function_decl "print_int" [node (Ast.Ret None)]
    ];
    "builtin functions available", check_program [
      function_decl "f" [node (Ast.SCall (node (Ast.Id "print_int"), [int_exp]));
                          node (Ast.Ret None)]
    ];
    "duplicate parameters", reject_program [
      function_decl ~args:[Ast.TInt, "x"; Ast.TBool, "x"] "f" [node (Ast.Ret None)]
    ];
    "undefined parameter type", reject_program [
      function_decl ~args:[Ast.TRef (Ast.RStruct "Missing"), "x"] "f" [node (Ast.Ret None)]
    ];
    "undefined return type", reject_program [
      function_decl ~ret:(Ast.RetVal (Ast.TNullRef (Ast.RStruct "Missing"))) "f"
        [node (Ast.Ret (Some (node (Ast.CNull (Ast.RStruct "Missing")))))]
    ];
    "parameter may shadow a global", check_program [
      global_decl "x" int_exp;
      function_decl ~args:[Ast.TBool, "x"] ~ret:(Ast.RetVal Ast.TBool) "f"
        [node (Ast.Ret (Some (node (Ast.Id "x"))))]
    ];
    "non-void function must return", reject_program [
      function_decl ~ret:(Ast.RetVal Ast.TInt) "f" []
    ];
    "void function must explicitly return", reject_program [function_decl "f" []];
    "both branches return", check_program [
      function_decl ~ret:(Ast.RetVal Ast.TInt) "f" [
        node (Ast.If (node (Ast.CBool true),
                      [node (Ast.Ret (Some int_exp))], [node (Ast.Ret (Some int_exp))]))
      ]
    ];
    "one returning branch is insufficient", reject_program [
      function_decl ~ret:(Ast.RetVal Ast.TInt) "f" [
        node (Ast.If (node (Ast.CBool true), [node (Ast.Ret (Some int_exp))], []))
      ]
    ]
  ])
]
