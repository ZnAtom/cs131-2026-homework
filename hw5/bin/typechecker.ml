open Ast
open Astlib
open Tctxt

(* Error Reporting ---------------------------------------------------------- *)
(* NOTE: Use type_error to report error messages for ill-typed programs. *)

exception TypeError of string

let type_error (l : 'a node) (err : string) =
  let (_, (s, e), _) = l.loc in
  raise (TypeError (Printf.sprintf "[%d, %d] %s" s e err))


(* initial context: G0 ------------------------------------------------------ *)
(* The Oat types of the Oat built-in functions *)
let builtins =
  [ "array_of_string",  ([TRef RString],  RetVal (TRef(RArray TInt)))
  ; "string_of_array",  ([TRef(RArray TInt)], RetVal (TRef RString))
  ; "length_of_string", ([TRef RString],  RetVal TInt)
  ; "string_of_int",    ([TInt], RetVal (TRef RString))
  ; "string_cat",       ([TRef RString; TRef RString], RetVal (TRef RString))
  ; "print_string",     ([TRef RString],  RetVoid)
  ; "print_int",        ([TInt], RetVoid)
  ; "print_bool",       ([TBool], RetVoid)
  ]

(* binary operation types --------------------------------------------------- *)
let typ_of_binop : Ast.binop -> Ast.ty * Ast.ty * Ast.ty = function
  | Add | Mul | Sub | Shl | Shr | Sar | IAnd | IOr -> (TInt, TInt, TInt)
  | Lt | Lte | Gt | Gte -> (TInt, TInt, TBool)
  | And | Or -> (TBool, TBool, TBool)
  | Eq | Neq -> failwith "typ_of_binop called on polymorphic == or !="

(* unary operation types ---------------------------------------------------- *)
let typ_of_unop : Ast.unop -> Ast.ty * Ast.ty = function
  | Neg | Bitnot -> (TInt, TInt)
  | Lognot       -> (TBool, TBool)

(* subtyping ---------------------------------------------------------------- *)
(* Decides whether H |- t1 <: t2
    - assumes that H contains the declarations of all the possible struct types

    - you will want to introduce addition (possibly mutually recursive)
      helper functions to implement the different judgments of the subtyping
      relation. We have included a template for subtype_ref to get you started.
      (Don't forget about OCaml's 'and' keyword.)
*)
let rec subtype (c : Tctxt.t) (t1 : Ast.ty) (t2 : Ast.ty) : bool =
  match t1, t2 with
  | TInt, TInt -> true
  | TBool,TBool -> true
  | TRef r1, TRef r2 -> subtype_ref c r1 r2
  | TNullRef r1, TNullRef r2 -> subtype_ref c r1 r2
  | TRef r1, TNullRef r2 -> subtype_ref c r1 r2
  | _ -> false



(* Decides whether H |-r ref1 <: ref2 *)
and subtype_ref (c : Tctxt.t) (t1 : Ast.rty) (t2 : Ast.rty) : bool =
  match t1, t2 with
  | RString, RString -> true
  | RArray a1, RArray a2 -> a1 = a2
  | RStruct s1, RStruct s2 -> struct_subr_subtype c s1 s2
  | RFun (a1, r1), RFun (a2, r2) -> List.length a1 = List.length a2
  && List.for_all2 (fun x1 x2 -> subtype c x2 x1) a1 a2
  && subtype_ret c r1 r2
  | _ -> false

and subtype_ret (c : Tctxt.t) (r1 : Ast.ret_ty) (r2 : Ast.ret_ty) : bool =
  match r1,r2 with
  | RetVoid, RetVoid -> true
  | RetVal t1, RetVal t2 -> subtype c t1 t2
  | _ -> false

and struct_subr_subtype (c : Tctxt.t) (s1 : Ast.id) (s2 : Ast.id) : bool =
  match Tctxt.lookup_struct_option s1 c, Tctxt.lookup_struct_option s2 c with
  | Some fs1, Some fs2 ->
    let rec is_prefix a b =
      match a, b with
      | _, [] -> true
      | f1 :: rest1, f2 :: rest2 ->
        f1.fieldName = f2.fieldName
        && f1.ftyp = f2.ftyp
        && is_prefix rest1 rest2
      | [], _ :: _ -> false
      in
      is_prefix fs1 fs2
  |_ -> false


(* well-formed types -------------------------------------------------------- *)
(* Implement a (set of) functions that check that types are well formed according
   to the H |- t and related inference rules

    - the function should succeed by returning () if the type is well-formed
      according to the rules

    - the function should fail using the "type_error" helper function if the
      type is not well formed

    - l is just an ast node that provides source location information for
      generating error messages (it's only needed for the type_error generation)

    - tc contains the structure definition context
 *)
let rec typecheck_ty (l : 'a Ast.node) (tc : Tctxt.t) (t : Ast.ty) : unit =
  match t with
  | TInt |TBool -> ()
  | TRef r | TNullRef r -> typecheck_rty l tc r

and typecheck_rty (l : 'a Ast.node) (tc : Tctxt.t) (r : Ast.rty) : unit =
  match r with
  | RString -> ()
  | RArray t -> typecheck_ty l tc t
  | RStruct s ->
    if Tctxt.lookup_struct_option s tc = None
      then type_error l ("undefined struct type " ^ s)
  | RFun (args, ret) ->
    List.iter (typecheck_ty l tc) args;
    typecheck_rt l tc ret

and typecheck_rt (l : 'a Ast.node) (tc : Tctxt.t) (r : Ast.ret_ty) : unit =
  match r with
  | RetVoid -> ()
  | RetVal t -> typecheck_ty l tc t

(* A helper function to determine whether a type allows the null value *)
let is_nullable_ty (t : Ast.ty) : bool =
  match t with
  | TNullRef _ -> true
  | _ -> false

(* typechecking expressions ------------------------------------------------- *)
(* Typechecks an expression in the typing context c, returns the type of the
   expression.  This function should implement the inference rules given in the
   oat.pdf specification.  There, they are written:

       H; G; L |- exp : t

   See tctxt.ml for the implementation of the context c, which represents the
   four typing contexts: H - for structure definitions G - for global
   identifiers L - for local identifiers

   Returns the (most precise) type for the expression, if it is type correct
   according to the inference rules.

   Uses the type_error function to indicate a (useful!) error message if the
   expression is not type correct.  The exact wording of the error message is
   not important, but the fact that the error is raised, is important.  (Our
   tests also do not check the location information associated with the error.)

   Notes: - Structure values permit the programmer to write the fields in any
   order (compared with the structure definition).  This means that, given the
   declaration struct T { a:int; b:int; c:int } The expression new T {b=3; c=4;
   a=1} is well typed.  (You should sort the fields to compare them.)

*)
let rec typecheck_exp (c : Tctxt.t) (e : Ast.exp node) : Ast.ty =
  match e.elt with
| CInt _ -> TInt
| CBool _ -> TBool
| CStr _ -> TRef RString
| CNull r ->
    typecheck_ty e c (TRef r);
    TNullRef r
| Id id ->
    (match Tctxt.lookup_option id c with
     | Some t -> t
     | None -> type_error e ("undefined identifier " ^ id))
| CArr (t, es) ->
    typecheck_ty e c t;
    List.iter (fun ei ->
        if not (subtype c (typecheck_exp c ei) t)
        then type_error ei "incompatible array element type") es;
    TRef (RArray t)

| NewArr (t, e1) ->
    typecheck_ty e c t;
    if not (subtype c (typecheck_exp c e1) TInt)
    then type_error e1 "array length must be an int";
    if not (t = TInt || t = TBool || is_nullable_ty t)
    then type_error e "array element type cannot be default initialized";
    TRef (RArray t)

| NewArrInit (t, e1, x, e2) ->
    typecheck_ty e c t;
    if not (subtype c (typecheck_exp c e1) TInt)
    then type_error e1 "array length must be an int";
    if Tctxt.lookup_local_option x c <> None
    then type_error e ("initializer index " ^ x ^ " shadows a local");
    let c' = Tctxt.add_local c x TInt in
    if not (subtype c (typecheck_exp c' e2) t)
    then type_error e2 "incompatible array initializer type";
    TRef (RArray t)

| Index (e1, e2) ->
    (match typecheck_exp c e1 with
     | TRef (RArray t) ->
         if not (subtype c (typecheck_exp c e2) TInt)
         then type_error e2 "array index must be an int";
         t
     | _ -> type_error e1 "indexing a non-array (or possibly-null array)")

| Length e1 ->
    (match typecheck_exp c e1 with
     | TRef (RArray _) -> TInt
     | _ -> type_error e1 "length of a non-array (or possibly-null array)")

| CStruct (s, inits) ->
    let fs =
      match Tctxt.lookup_struct_option s c with
      | Some fs -> fs
      | None -> type_error e ("undefined struct type " ^ s)
    in
    List.iter (fun f ->
        match List.assoc_opt f.fieldName inits with
        | None -> type_error e ("missing field " ^ f.fieldName)
        | Some ei ->
            if not (subtype c (typecheck_exp c ei) f.ftyp)
            then type_error ei ("bad type for field " ^ f.fieldName)) fs;
    List.iter (fun (name, _) ->
        if not (List.exists (fun f -> f.fieldName = name) fs)
        then type_error e ("unknown field " ^ name)) inits;
    if List.length inits <> List.length fs
    then type_error e ("duplicate field in " ^ s);
    TRef (RStruct s)

| Proj (e1, f) ->
    (match typecheck_exp c e1 with
     | TRef (RStruct s) ->
         (match Tctxt.lookup_field_option s f c with
          | Some t -> t
          | None -> type_error e ("no field " ^ f ^ " in struct " ^ s))
     | _ -> type_error e1 "projection from a non-struct (or possibly-null struct)")

| Call (ef, args) ->
    (match typecheck_exp c ef with
     | TRef (RFun (params, ret)) ->
         if List.length params <> List.length args
         then type_error e "wrong number of arguments";
         List.iter2 (fun p a ->
             if not (subtype c (typecheck_exp c a) p)
             then type_error a "argument type mismatch") params args;
         (match ret with
          | RetVal t -> t
          | RetVoid -> type_error e "void function used as a value")
     | _ -> type_error ef "call of a non-function (or possibly-null function pointer)")

| Bop ((Eq | Neq), e1, e2) ->
    let t1 = typecheck_exp c e1 in
    let t2 = typecheck_exp c e2 in
    if subtype c t1 t2 && subtype c t2 t1 then TBool
    else type_error e "operands of == / != are not compatible"

| Bop (op, e1, e2) ->
    let (want1, want2, tres) = typ_of_binop op in
    if subtype c (typecheck_exp c e1) want1
       && subtype c (typecheck_exp c e2) want2
    then tres
    else type_error e ("bad operand types for " ^ Astlib.string_of_binop op)

| Uop (op, e1) ->
    let (want, tres) = typ_of_unop op in
    if subtype c (typecheck_exp c e1) want then tres
    else type_error e ("bad operand type for " ^ Astlib.string_of_unop op)





(* statements --------------------------------------------------------------- *)

(* Typecheck a statement 
   This function should implement the statment typechecking rules from oat.pdf.  

   Inputs:
    - tc: the type context
    - s: the statement node
    - to_ret: the desired return type (from the function declaration)

   Returns:
     - the new type context (which includes newly declared variables in scope
       after this statement)

     - A boolean indicating the return behavior of a statement:
        false:  might not return
        true: definitely returns

        in the branching statements, the return behavior of the branching
        statement is the conjunction of the return behavior of the two
        branches: both both branches must definitely return in order for
        the whole statement to definitely return.

        Intuitively: if one of the two branches of a conditional does not
        contain a return statement, then the entire conditional statement might
        not return.

        looping constructs never definitely return

   Uses the type_error function to indicate a (useful!) error message if the
   statement is not type correct.  The exact wording of the error message is
   not important, but the fact that the error is raised, is important.  (Our
   tests also do not check the location information associated with the error.)

   - You will probably find it convenient to add a helper function that implements the
     block typecheck rules.
*)
let rec typecheck_stmt_with_funs (funs : id list option) (tc : Tctxt.t) (s:Ast.stmt node) (to_ret:ret_ty) : Tctxt.t * bool =
  match s.elt with
  | Assn (lhs, rhs) ->
      let t = typecheck_exp tc lhs in
      (match lhs.elt with
       | Id x ->
           (match Tctxt.lookup_local_option x tc with
            | Some _ -> ()
            | None ->
                let is_global_fun =
                  match funs with
                  | Some fn_ids -> List.mem x fn_ids
                  | None ->
                      (match Tctxt.lookup_global_option x tc with
                       | Some (TRef (RFun _)) -> true
                       | _ -> false)
                in
                if is_global_fun then
                  type_error lhs "cannot assign to a global function")
       | Index _ | Proj _ -> ()
       | _ -> type_error lhs "invalid assignment target");
      if not (subtype tc (typecheck_exp tc rhs) t) then
        type_error rhs "assignment type mismatch";
      (tc, false)

  | Decl (x, e) ->
      let t = typecheck_exp tc e in
      if Tctxt.lookup_local_option x tc <> None then
        type_error s ("redeclaration of local " ^ x);
      (Tctxt.add_local tc x t, false)

  | SCall (f, args) ->
      (match typecheck_exp tc f with
       | TRef (RFun (params, RetVoid)) ->
           if List.length params <> List.length args then
             type_error s "wrong number of arguments";
           List.iter2 (fun p a ->
               if not (subtype tc (typecheck_exp tc a) p)
               then type_error a "argument type mismatch") params args;
           (tc, false)
       | TRef (RFun (_, RetVal _)) ->
           type_error s "non-void function used as a statement"
       | _ -> type_error f "call of a non-function")

  | Ret None ->
      (match to_ret with
       | RetVoid -> (tc, true)
       | RetVal _ -> type_error s "return without a value in a non-void function")

  | Ret (Some e) ->
      (match to_ret with
       | RetVoid -> type_error s "return with a value in a void function"
       | RetVal t ->
           if not (subtype tc (typecheck_exp tc e) t) then
             type_error e "return type mismatch";
           (tc, true))

  | If (e, b1, b2) ->
      if not (subtype tc (typecheck_exp tc e) TBool) then
        type_error e "if condition must be bool";
      let (_, r1) = typecheck_block_with_funs funs tc b1 to_ret in
      let (_, r2) = typecheck_block_with_funs funs tc b2 to_ret in
      (tc, r1 && r2)

  | Cast (r, x, e, b1, b2) ->
      typecheck_rty s tc r;
      (match typecheck_exp tc e with
       | TNullRef r0 ->
           if not (subtype_ref tc r0 r) then
             type_error e "incompatible if? cast";
           let (_, r1) = typecheck_block_with_funs funs (Tctxt.add_local tc x (TRef r)) b1 to_ret in
           let (_, r2) = typecheck_block_with_funs funs tc b2 to_ret in
           (tc, r1 && r2)
       | _ -> type_error e "if? expects a possibly-null reference")

  | While (e, b) ->
      if not (subtype tc (typecheck_exp tc e) TBool) then
        type_error e "while condition must be bool";
      let _ = typecheck_block_with_funs funs tc b to_ret in
      (tc, false)

  | For (vdecls, eopt, sopt, body) ->
      let tc' =
        List.fold_left (fun c (x, e) ->
            let t = typecheck_exp c e in
            if Tctxt.lookup_local_option x c <> None then
              type_error s ("redeclaration of loop variable " ^ x);
            Tctxt.add_local c x t) tc vdecls
      in
      (match eopt with
       | Some e ->
           if not (subtype tc' (typecheck_exp tc' e) TBool) then
             type_error e "for condition must be bool"
       | None -> ());
      (match sopt with
       | Some st ->
           let (_, r) = typecheck_stmt_with_funs funs tc' st to_ret in
           if r then type_error st "loop step must not return"
       | None -> ());
      let _ = typecheck_block_with_funs funs tc' body to_ret in
      (tc, false)

and typecheck_block_with_funs (funs : id list option) (tc : Tctxt.t) (b : Ast.block) (to_ret : ret_ty) : Tctxt.t * bool =
  match b with
  | [] -> (tc, false)
  | [s] -> typecheck_stmt_with_funs funs tc s to_ret
  | s :: rest ->
      let (tc', r) = typecheck_stmt_with_funs funs tc s to_ret in
      if r then type_error s "unreachable code after return";
      typecheck_block_with_funs funs tc' rest to_ret

let typecheck_stmt (tc : Tctxt.t) (s:Ast.stmt node) (to_ret:ret_ty) : Tctxt.t * bool =
  typecheck_stmt_with_funs None tc s to_ret

let typecheck_block (tc : Tctxt.t) (b : Ast.block) (to_ret : ret_ty) : Tctxt.t * bool =
  typecheck_block_with_funs None tc b to_ret

(* struct type declarations ------------------------------------------------- *)
(* Here is an example of how to implement the TYP_TDECLOK rule, which is 
   is needed elswhere in the type system.
 *)

(* Helper function to look for duplicate field names *)
let rec check_dups (fs : field list) =
  match fs with
  | [] -> false
  | h :: t -> (List.exists (fun x -> x.fieldName = h.fieldName) t) || check_dups t

let typecheck_tdecl (tc : Tctxt.t) (id : id) (fs : field list)  (l : 'a Ast.node) : unit =
  if check_dups fs
  then type_error l ("Repeated fields in " ^ id) 
  else List.iter (fun f -> typecheck_ty l tc f.ftyp) fs

(* function declarations ---------------------------------------------------- *)
(* typecheck a function declaration 
    - ensures formal parameters are distinct
    - extends the local context with the types of the formal parameters to the 
      function
    - typechecks the body of the function (passing in the expected return type
    - checks that the function actually returns
*)
let typecheck_fdecl_with_funs (funs : id list option) (tc : Tctxt.t) (f : Ast.fdecl) (l : 'a Ast.node) : unit =
  typecheck_rt l tc f.frtyp;
  let locals = List.fold_left (fun c (t, x) ->
      typecheck_ty l tc t;
      if Tctxt.lookup_local_option x c <> None then
        type_error l ("duplicate parameter " ^ x);
      Tctxt.add_local c x t
    ) { tc with locals = [] } f.args
  in
  let (_, returns) = typecheck_block_with_funs funs locals f.body f.frtyp in
  if not returns then
    type_error l ("function " ^ f.fname ^ " may not return")

let typecheck_fdecl (tc : Tctxt.t) (f : Ast.fdecl) (l : 'a Ast.node) : unit =
  typecheck_fdecl_with_funs None tc f l

(* creating the typchecking context ----------------------------------------- *)

(* The following functions correspond to the
   judgments that create the global typechecking context.

   create_struct_ctxt: - adds all the struct types to the struct 'H'
   context (checking to see that there are no duplicate fields

     H |-s prog ==> H'


   create_function_ctxt: - adds the the function identifiers and their
   types to the 'G' context (ensuring that there are no redeclared
   function identifiers)

     H ; G1 |-f prog ==> G2


   create_global_ctxt: - typechecks the global initializers and adds
   their identifiers to the 'G' global context

     H ; G1 |-g prog ==> G2    


   NOTE: global initializers may mention function identifiers as
   constants, but can mention only other global values that were declared earlier
*)

let create_struct_ctxt (p:Ast.prog) : Tctxt.t =
  List.fold_left (fun tc -> function
      | Gtdecl ({ elt = (id, fs) } as l) ->
          if Tctxt.lookup_struct_option id tc <> None then
            type_error l ("duplicate struct " ^ id);
          Tctxt.add_struct tc id fs
      | _ -> tc
    ) Tctxt.empty p

let create_function_ctxt (tc:Tctxt.t) (p:Ast.prog) : Tctxt.t =
  let initial = List.fold_left (fun c (name, (args, ret)) ->
      Tctxt.add_global c name (TRef (RFun (args, ret)))
    ) tc builtins
  in
  List.fold_left (fun c -> function
      | Gfdecl ({ elt = f } as l) ->
          if Tctxt.lookup_global_option f.fname c <> None then
            type_error l ("duplicate function " ^ f.fname);
          let ty = TRef (RFun (List.map fst f.args, f.frtyp)) in
          typecheck_ty l c ty;
          Tctxt.add_global c f.fname ty
      | _ -> c
    ) initial p

let create_global_ctxt (tc:Tctxt.t) (p:Ast.prog) : Tctxt.t =
  List.fold_left (fun c -> function
      | Gvdecl ({ elt = g } as l) ->
          if Tctxt.lookup_global_option g.name c <> None then
            type_error l ("duplicate global " ^ g.name);
          let ty = typecheck_exp { c with locals = [] } g.init in
          Tctxt.add_global c g.name ty
      | _ -> c
    ) tc p


(* This function implements the |- prog and the H ; G |- prog 
   rules of the oat.pdf specification.   
*)
let typecheck_program (p:Ast.prog) : unit =
  let sc = create_struct_ctxt p in
  let fc = create_function_ctxt sc p in
  let tc = create_global_ctxt fc p in
  let fun_ids =
    List.map fst builtins
    @ List.filter_map (function Gfdecl { elt = f } -> Some f.fname | _ -> None) p
  in
  List.iter (fun p ->
    match p with
    | Gfdecl ({elt=f} as l) -> typecheck_fdecl_with_funs (Some fun_ids) tc f l
    | Gtdecl ({elt=(id, fs)} as l) -> typecheck_tdecl tc id fs l
    | _ -> ()) p
