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

let student_local_tests : suite = [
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
