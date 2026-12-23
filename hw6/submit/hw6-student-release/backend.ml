(* ll ir compilation -------------------------------------------------------- *)
open Ll
open Llutil
open X86
module Platform = Util.Platform

(* Backend "Layout" compilation strategy ------------------------------------ *)


(* allocated llvmlite function bodies --------------------------------------- *)

module Alloc = struct

(* X86 locations *)
type loc =
  | LVoid               (* no storage *)
  | LReg of X86.reg     (* x86 register *)
  | LStk of int         (* a stack slot offset from %rbp (not a byte offset!)*)
  | LLbl of X86.lbl     (* an assembler label *)

type operand = 
  | Null
  | Const of int64
  | Gid of X86.lbl
  | Loc of loc

type insn =
  | ILbl of loc
  | PMov of (loc * ty * operand) list
  | Binop of loc * bop * ty * operand * operand
  | Alloca of loc * ty
  | Load of loc * ty * operand
  | Store of ty * operand * operand
  | Icmp of loc * Ll.cnd * ty * operand * operand
  | Call of loc * ty * operand * (ty * operand) list
  | Bitcast of loc * ty * operand * ty
  | Gep of loc * ty * operand * operand list
  | Ret of ty * operand option
  | Br of loc
  | Cbr of operand * loc * loc

let str_loc = function
  | LVoid  -> "LVoid"
  | LReg r  -> X86.string_of_reg r
  | LStk n -> Printf.sprintf "LStk %d" n
  | LLbl l -> l

let str_operand = function
  | Null -> "null"
  | Const x -> "Const _"
  | Gid l -> l
  | Loc l -> str_loc l


module LocSet = Set.Make (struct type t = loc let compare = compare end)
module UidSet = Datastructures.UidS

type fbody = (insn * LocSet.t) list

let map_operand f g : Ll.operand -> operand = function
  | Null -> Null
  | Const i -> Const i
  | Gid x -> Gid (g x)
  | Id u -> Loc (f u)

let map_insn f g : uid * Ll.insn -> insn = 
  let mo = map_operand f g in function
  | x, Binop (b,t,o,o') -> Binop (f x, b,t,mo o,mo o')
  | x, Alloca t         -> Alloca (f x, t)
  | x, Load (t,o)       -> Load (f x, t, mo o)
  | _, Store (t,o,o')   -> Store (t, mo o, mo o')
  | x, Icmp (c,t,o,o')  -> Icmp (f x, c, t, mo o, mo o')
  | x, Call (t,o,args)  -> Call (f x, t, mo o, List.map (fun (t,o) -> t, mo o) args)
  | x, Bitcast (t,o,t') -> Bitcast (f x, t, mo o, t')
  | x, Gep (t,o,is)     -> Gep (f x, t, mo o, List.map mo is)

let map_terminator f g : uid * Ll.terminator -> insn = 
  let mo = map_operand f g in function
  | _, Ret (t,None)   -> Ret (t, None)
  | _, Ret (t,Some o) -> Ret (t, Some (mo o))
  | _, Br l           -> Br (f l)
  | _, Cbr (o,l,l')   -> Cbr (mo o,f l,f l')

let map_lset f (s:UidSet.t) : LocSet.t =
  UidSet.fold (fun x t -> LocSet.add (f x) t) s LocSet.empty

let of_block
    (f:Ll.uid -> loc)
    (g:Ll.gid -> X86.lbl)
    (live_in:uid -> UidSet.t)
    (b:Ll.block) : fbody =
  List.map (fun (u,i) ->
      (* Uncomment this to enable verbose debugging output... *)
      (* Platform.verb @@ Printf.sprintf 
         "  * of_block: %s live_in = %s\n" u (UidSet.to_string (live_in u)); *)
      map_insn f g (u,i), map_lset f @@ live_in u) b.insns
  @ let x,t = b.term in
    [map_terminator f g (x,t), map_lset f @@ live_in x]
                                
let of_lbl_block f g live_in (l,b:Ll.lbl * Ll.block) : fbody =
  (ILbl (f l), map_lset f @@ live_in l)::of_block f g live_in b

let of_cfg
    (f : Ll.uid -> loc)
    (g : Ll.gid -> X86.lbl)
    (live_in : uid -> UidSet.t)
    (e, bs : Ll.cfg) : fbody =
  List.(flatten @@ of_block f g live_in e :: map (of_lbl_block f g live_in) bs)

end

module LocSet = Alloc.LocSet
module UidSet = Alloc.UidSet

let str_locset (lo:LocSet.t) : string =
  String.concat " " (List.map Alloc.str_loc (LocSet.elements lo))


(* streams of x86 instructions ---------------------------------------------- *)

type x86elt = 
  | I of X86.ins
  | L of (X86.lbl * bool)

type x86stream = x86elt list 

let lift : X86.ins list -> x86stream =
  List.rev_map (fun i -> I i)

let ( >@ ) x y = y @ x
let ( >:: ) x y = y :: x

let prog_of_x86stream : x86stream -> X86.prog =
  let rec loop p iis = function
    | [] -> (match iis with [] -> p | _ -> failwith "stream has no initial label")
    | (I i)::s' -> loop p (i::iis) s'
    | (L (l,global))::s' -> loop ({ lbl=l; global; asm=Text iis }::p) [] s'
  in loop [] []


(* locals and layout -------------------------------------------------------- *)

(* The layout for this version of the backend is slightly more complex
   than we saw earlier.  It consists of 
     - uid_loc a function that maps LL uids to their target x86 locations
     - the number of bytes to be allocated on the stack due to spills
*)

type layout = 
  { uid_loc : uid -> Alloc.loc
  ; spill_bytes : int
  }

(* The liveness analysis will return a record, with fields live_in and live_out,
   which are functions from uid to the set of variables that are live in (or
   live out) at a given program point denoted by the uid *)
type liveness = Liveness.liveness

(* The set of all caller-save registers available for register allocation *)
let caller_save : LocSet.t =
  [ Rdi; Rsi; Rdx; Rcx; R09; R08; Rax; R10; R11 ]
  |> List.map (fun r -> Alloc.LReg r) |> LocSet.of_list

(* excludes Rbp, Rsp, and Rip, since they have special meanings 
   The current backend does not use callee-save registers except in
   the special case of through registers.  It uses R15 as a function
   pointer, but ensures that it is saved/restored.
*)
let callee_save : LocSet.t =
  [ Rbx; R12; R13; R14; R15 ]
  |> List.map (fun r -> Alloc.LReg r) |> LocSet.of_list

let arg_reg : int -> X86.reg option = function
  | 0 -> Some Rdi
  | 1 -> Some Rsi
  | 2 -> Some Rdx
  | 3 -> Some Rcx
  | 4 -> Some R08
  | 5 -> Some R09
  | n -> None

let arg_loc (n:int) : Alloc.loc = 
  match arg_reg n with
  | Some r -> Alloc.LReg r
  | None -> Alloc.LStk (n-4)

let alloc_fdecl (layout:layout) (liveness:liveness) (f:Ll.fdecl) : Alloc.fbody =
  let dst  = List.map layout.uid_loc f.f_param in
  let tdst = List.combine (fst f.f_ty) dst in
  let movs = List.mapi (fun i (t,x) -> x, t, Alloc.Loc (arg_loc i)) tdst in
    (Alloc.PMov movs, LocSet.of_list dst)
  :: Alloc.of_cfg layout.uid_loc Platform.mangle liveness.live_in f.f_cfg

(* compiling operands  ------------------------------------------------------ *)

let compile_operand : Alloc.operand -> X86.operand = 
  let open Alloc in function
  | Null -> Asm.(~$0)
  | Const i -> Asm.(Imm (Lit i))
  | Gid l -> Asm.(~$$l)
  | Loc LVoid -> failwith "compiling uid without location"
  | Loc (LStk i) -> Asm.(Ind3 (Lit (Int64.of_int @@ i * 8), Rbp))
  | Loc (LReg r) -> Asm.(~%r)
  | Loc (LLbl l) -> Asm.(Ind1 (Lbl l))

let emit_mov (src:X86.operand) (dst:X86.operand) : x86stream = 
  let open X86 in match src, dst with
  | Imm (Lbl l), Reg _ -> lift Asm.[ Leaq, [Ind3 (Lbl l, Rip); dst ] ]
  | Imm (Lbl l), _     -> lift Asm.[ Leaq, [Ind3 (Lbl l, Rip); ~%Rax ]
                                   ; Movq, [~%Rax; dst ] ]
  | Reg r, Reg r' when r = r' -> []
  | Reg _, _ -> lift Asm.[ Movq, [src; dst] ]
  | _, Reg _ -> lift Asm.[ Movq, [src; dst] ]
  | _, _     -> lift Asm.[ Pushq, [src]; Popq,  [dst] ]


(* compiling parallel moves ------------------------------------------------- *)

(* Compiles a parallel move instruction into a sequence of moves, pushing and
   popping values to the stack when there are not enough registers to directly
   shuffle the sources to the targets. It uses liveness information to simply 
   not move dead operands.

   The PMov instruction is used at the beginning of a function declaration to 
   move the incoming arguments to their destination uids/registers.  
   compile_pmov is directly used when compiling a function call to move 
   the arguments.

   Inputs:
      live - the liveness information
      ol   - a list of triples of the form (dest, type, src)

   Note: the destinations are assumed to be distinct, but might also be sources

   Outputs:
      an x86 instruction stream that (efficiently) moves each src to its 
      destination

   The algorithm works like this:
      1. Filter out the triples in which srcs are dead or already in the right
          place. (none of those need to be moved)

   Then do a recursive algorithm that processes the remaining list of triples:
      2. See if there are triples of the form (dest, type, src) where dest
         is not also source in some other triple.  For each such triple we can 
         directly move the src to its dest (which won't "clobber" some other 
         source).  These are the "ready" moves.

      3. If there are no "ready" moves to make (i.e. every destination is also
         a source of some other triple), we pick the first triple, push its 
         src to the stack, recursively process the remaining list, and then
         pop the stack into the destination.

        ol          ol'          2           2             3           2         
      x <- y      x <- y       w <- x     MOV x, w      MOV x, w     MOV x, w
      z <- z  ==>         ==>  ------ ==> -------- ==>  PUSH y   ==> PUSH y
      w <- x      w <- x       x <- y     x <- y        y <- z       MOV z, y
      y <- z      y <- z       y <- z     y <- z        POP x        POP x

*)

let compile_pmov live (ol:(Alloc.loc * Ll.ty * Alloc.operand) list) : x86stream =
  let open Alloc in
  let module OpSet = Set.Make (struct type t = operand let compare = compare end) in

  (* Filter the moves to keep the needed ones:
     The operands that actually need to be moved are those that are
         - not in the right location already, and
         - still live                                                         *)
  let ol' = List.filter (fun (x, _, o) -> Loc x <> o && LocSet.mem x live) ol in

  let rec loop outstream ol =
    (* Find the _set_ of all sources that still need to be moved. *)
    let srcs = List.fold_left (fun s (_, _, o) -> OpSet.add o s) OpSet.empty ol in
    match List.partition (fun (x, _, o) -> OpSet.mem (Loc x) srcs) ol with
    | [], [] -> outstream

    (* when no moves are ready to be emitted, push onto stack *)
    | (x,_,o)::ol', [] -> 
       let os = loop (outstream >:: I Asm.( Pushq, [compile_operand o]))
                     ol' in
       os >:: I Asm.( Popq, [compile_operand (Loc x)] )

    (* when some destination of a move is not also a source *)
    | ol', ready ->
      loop (List.fold_left (fun os (x,_,o) ->
          os >@
          emit_mov (compile_operand o) (compile_operand (Loc x))) outstream ready)
        ol'
  in
  loop [] ol'


(* compiling call  ---------------------------------------------------------- *)

let compile_call live (fo:Alloc.operand) (os:(ty * Alloc.operand) list) : x86stream = 
  let oreg, ostk, _ = 
    List.fold_left (fun (oreg, ostk, i) (t, o) ->
        match arg_reg i with
        | Some r -> (Alloc.LReg r, t, o)::oreg, ostk, i+1
        | None -> oreg, o::ostk, i+1
      ) ([], [], 0) os in
  let nstack = List.length ostk in
  let live' = LocSet.of_list @@ List.map (fun (r,_,_) -> r) oreg in
  lift (List.map (fun o -> Pushq, [compile_operand o]) ostk)
  >@ compile_pmov (LocSet.union live live') oreg
  >:: I Asm.( Callq, [compile_operand fo] )
  >@ lift (if nstack <= 0 then []
           else Asm.[ Addq, [~$(nstack * 8); ~%Rsp] ])


(* compiling getelementptr (gep)  ------------------------------------------- *)

let rec size_ty tdecls t : int =
  begin match t with
    | Void | I8 | Fun _ -> 0
    | I1 | I64 | Ptr _ -> 8 (* Target 64-bit only subset of X86 *)
    | Struct ts -> List.fold_left (fun acc t -> acc + (size_ty tdecls t)) 0 ts
    | Array (n, t) -> n * (size_ty tdecls t)
    | Namedt id -> size_ty tdecls (List.assoc id tdecls)
  end

(* Compute the size of the offset (in bytes) of the nth element of a region
   of memory whose types are given by the list. Also returns the nth type. *)
let index_into tdecls (ts:ty list) (n:int) : int * ty =
  let rec loop ts n acc =
    begin match (ts, n) with
      | (u::_, 0) -> (acc, u)
      | (u::us, n) -> loop us (n-1) (acc + (size_ty tdecls u))
      | _ -> failwith "index_into encountered bogus index"
    end
  in loop ts n 0

let imm_of_int (n:int) = Imm (Lit (Int64.of_int n))

let compile_getelementptr tdecls (t:Ll.ty) (o:Alloc.operand)
    (path: Alloc.operand list) : x86stream  =

  let rec loop ty path (code : x86stream) =
    match (ty, path) with
    | (_, []) -> code

    | (Struct ts, Alloc.Const n::rest) ->
       let (offset, u) = index_into tdecls ts (Int64.to_int n) in
       loop u rest @@ (
         code >:: I Asm.(Addq, [~$offset; ~%Rax])
       )
         
    | (Array(_, u), Alloc.Const n::rest) ->
       (* Statically calculate the offset *)
       let offset = (size_ty tdecls u) * (Int64.to_int n) in
       loop u rest @@ (
         code >:: I Asm.(Addq, [~$offset; ~%Rax])
       )
         
    | (Array(_, u), offset_op::rest) ->
      loop u rest @@ (
        code >@
        ([I Asm.(Movq, [~%Rax; ~%Rcx])] >@
         (emit_mov (compile_operand offset_op) (Reg Rax)) >@
         [I Asm.(Imulq, [imm_of_int @@ size_ty tdecls u; ~%Rax])] >@
         [I Asm.(Addq, [~%Rcx; ~%Rax])] 
        )
      )
        
    | (Namedt t, p) -> loop (List.assoc t tdecls) p code

    | _ -> failwith "compile_gep encountered unsupported getelementptr data" in

  match t with
  | Ptr t -> loop (Array(0, t)) path (emit_mov (compile_operand o) (Reg Rax))
  | _ -> failwith "compile_gep got incorrect parameters"

(* compiling instructions within function bodies ---------------------------- *)


let compile_fbody tdecls (af:Alloc.fbody) : x86stream =
  let rec loop (af:Alloc.fbody) (outstream:x86stream) : x86stream =
    let cb = function
      | Ll.Add ->  Addq | Ll.Sub ->  Subq | Ll.Mul ->  Imulq
      | Ll.Shl ->  Shlq | Ll.Lshr -> Shrq | Ll.Ashr -> Sarq 
      | Ll.And ->  Andq | Ll.Or ->   Orq  | Ll.Xor ->  Xorq in
    let cc = function
      | Ll.Eq  -> Set Eq | Ll.Ne  -> Set Neq | Ll.Slt -> Set Lt
      | Ll.Sle -> Set Le | Ll.Sgt -> Set Gt  | Ll.Sge -> Set Ge in
    let co = compile_operand in

    let open Alloc in
    match af with
    | [] -> outstream

    | (ILbl (LLbl l), _)::rest ->
       loop rest @@ 
         (outstream
          >:: L (l, false) )

    | (PMov ol, live)::rest ->
       loop rest @@
         ( outstream
           >@ compile_pmov live ol )

    | (Icmp (LVoid, _,_,_,_), _)::rest ->  loop rest outstream
    | (Binop (LVoid, _,_,_,_), _)::rest -> loop rest outstream
    | (Alloca (LVoid, _), _)::rest -> loop rest outstream
    | (Bitcast (LVoid, _,_,_), _)::rest -> loop rest outstream
    | (Load (LVoid, _,_), _)::rest -> loop rest outstream
    | (Gep (LVoid, _,_,_), _)::rest -> loop rest outstream

    | (Icmp (x,c,t,a,Const n),live)::rest when Int64.of_int32 (Int64.to_int32 n) <> n ->
      loop ((Icmp (x,c,t,a,Loc (LReg Rcx)),live)::rest)
        (outstream >@ emit_mov (Imm (Lit n)) (Reg Rcx))
    | (Icmp (x, c,_,Loc (LReg o),o'), _)::rest ->
       loop rest @@
         ( outstream
           >@ lift Asm.[ Cmpq,       [co o'; ~%o]
                       ; cc c,       [co (Loc x)]
                       ; Andq,       [~$1; co (Loc x)] ] )


    | (Icmp (x, c,_,o,o'), _)::rest -> 
       loop rest @@
         ( outstream
           >@ emit_mov (co o) (Reg Rax)
           >@ lift Asm.[ Cmpq,       [co o'; ~%Rax]
                       ; cc c,       [co (Loc x)]
                       ; Andq,       [~$1; co (Loc x)] ] )

    (* Shift instructions must use Rcx or Immediate as second arg *)
    | (Binop (x, bop,_,o,o'), _)::rest
      when (bop = Shl || bop = Lshr || bop = Ashr)
      ->
       loop rest @@
         ( outstream
           >@ emit_mov (co o) (Reg Rax)
           >@ emit_mov (co o') (Reg Rcx)             
           >@ lift Asm.[ cb bop,     [~%Rcx; ~%Rax]
                       ; Movq,       [~%Rax; co (Loc x)] ] )

    | (Binop (LReg r, bop,_,o,o'), _)::rest
      when Loc (LReg r) = o' &&
        (bop = Add || bop = Mul || bop = And || bop = Or || bop = Xor) ->
      loop rest @@
         ( outstream
           >:: I Asm.( cb bop,       [co o; ~%r] ) )


    | (Binop (LReg r, b,_,o,o'), _)::rest when Loc (LReg r) <> o' ->
       loop rest @@
         ( outstream
           >@ emit_mov (co o) (Reg r)
           >:: I Asm.( cb b,       [co o'; ~%r] ) )

    | (Binop (x, b,_,o,o'), _)::rest ->
       loop rest @@
         ( outstream
           >@ emit_mov (co o) (Reg Rax)
           >@ lift Asm.[ cb b,       [co o'; ~%Rax]
                       ; Movq,       [~%Rax; co (Loc x)] ] )

    | (Alloca (x, at), _)::rest ->
       loop rest @@
         ( outstream
           >@ lift Asm.[ Subq, [~$(size_ty tdecls at); ~%Rsp]
                       ; Movq, [~%Rsp; co (Loc x)] ] )


    | (Bitcast (x, _,o,_), _)::rest ->
       loop rest @@ 
         ( outstream
           >@ emit_mov (co o) (Reg Rax)
           >:: I Asm.( Movq, [~%Rax; co (Loc x)] ) )


    | (Load (LReg x, _, Loc (LReg src)), _)::rest ->
       loop rest @@
         ( outstream 
           >:: I Asm.( Movq, [Ind2 src; ~%x] ) )

    | (Load (x, _, src), _)::rest ->
       loop rest @@
         ( outstream 
           >@ emit_mov (co src) (Reg Rax)
           >@ lift Asm.[ Movq, [Ind2 Rax; ~%Rax]
                       ; Movq, [~%Rax; co (Loc x)] ] )
      
    | (Store (_,Loc (LReg src),Loc (LReg dst)), _)::rest ->
       loop rest @@ 
         ( outstream 
           >:: I Asm.( Movq, [~%src; Ind2 dst] ) )

    | (Store (_,src,dst), _)::rest ->
       loop rest @@ 
         ( outstream 
           >@ emit_mov (co src) (Reg Rax)
           >@ emit_mov (co dst) (Reg Rcx)
           >:: I Asm.( Movq, [~%Rax; Ind2 Rcx] ) )

    | (Gep (x, at,o,os), _)::rest -> 
       loop rest @@ 
         ( outstream
           >@ compile_getelementptr tdecls at o os
           >:: I Asm.( Movq, [~%Rax; co (Loc x)] ) )

    | (Call (x, t,fo,os), live)::rest ->
      (* Corner: fo is Loc (LReg r) and r is used in the calling conventions.
         Then we use R15 to hold the function pointer, saving and restoring it, 
         since it is a callee-save register.                                  *)
      let fptr_op, init_fp, restore_fp =
        begin match fo with
          | Loc (LReg (Rdi | Rsi | Rdx | Rcx | R08 | R09)) ->
            Loc (LReg R15),
            [I Asm.(Pushq, [~%R15])] >@ (emit_mov (co fo) (Reg R15)),
            [I Asm.(Popq, [~%R15])]
          | _ -> fo, [], []     
        end
      in
      let () = Platform.verb @@ Printf.sprintf "call: %s live = %s\n"
          (str_operand fo) (str_locset live)
      in
       let save = LocSet.(elements @@ inter (remove x live) caller_save) in
       loop rest @@ 
       ( outstream
         >@ init_fp
         >@ lift (List.rev_map (fun x -> Pushq, [co (Loc x)]) save)
         >@ compile_call live fptr_op os
         >@ lift (List.map (fun x -> Popq, [co (Loc x)]) save)
         >@ restore_fp
         >@ (if t = Ll.Void || x = LVoid then [] 
             else lift Asm.[ Movq, [~%Rax; co (Loc x)] ]) )

    | (Ret (_,None), _)::rest ->
       loop rest @@ 
         ( outstream
           >@ lift Asm.[ Movq, [~%Rbp; ~%Rsp]
                       ; Popq, [~%Rbp]
                       ; Retq, [] ] )

    | (Ret (_,Some o), _)::rest ->
       loop rest @@ 
         ( outstream
           >@ emit_mov (co o) (Reg Rax)
           >@ lift Asm.[ Movq, [~%Rbp; ~%Rsp]
                       ; Popq, [~%Rbp]
                       ; Retq, [] ] )

    | (Br (LLbl l), _)::rest ->
       loop rest @@ 
         ( outstream
           >:: I Asm.( Jmp, [~$$l] ) )

    | (Cbr (Const i,(LLbl l1),(LLbl l2)), _)::rest ->
       loop rest @@
         ( outstream
           >:: (if i <> 0L
                then I Asm.( Jmp, [~$$l1] )
                else I Asm.( Jmp, [~$$l2] ) ) )

    | (Cbr (o,(LLbl l1),(LLbl l2)), _)::rest ->
       loop rest @@ 
         ( outstream
           >@ lift Asm.[ Cmpq,  [~$0; co o]
                       ; J Neq, [~$$l1]
                       ; Jmp,   [~$$l2] ] )

    | _ -> failwith "codegen failed to find instruction"
  in
  loop af []


(* compile_fdecl ------------------------------------------------------------ *)

(* Processes a function declaration by processing each of the subcomponents
   in turn:
     - first fold over the function parameters
     - then fold over the entry block
     - then fold over the subsequent blocks in their listed order
       To fold over a block:
           - fold over the label
           - then the instructions (in block order)
           - then the terminator

  See the examples no_reg_layout and greedy_layout for how to use this function.
*)
let fold_fdecl (f_param : 'a -> uid * Ll.ty -> 'a)
               (f_lbl  : 'a -> lbl -> 'a)
               (f_insn : 'a -> uid * Ll.insn -> 'a)
               (f_term : 'a -> uid * Ll.terminator -> 'a)
               (init:'a) (f:Ll.fdecl) : 'a =
  let fold_params ps a =
    List.fold_left f_param a ps in
  let fold_block {insns; term} a =
    f_term (List.fold_left f_insn a insns) term in
  let fold_lbl_block (l,blk) a =
    fold_block blk (f_lbl a l) in
  let fold_lbl_blocks bs a =
    List.fold_left (fun a b -> fold_lbl_block b a) a bs in
  let entry,bs = f.f_cfg in
  init 
  |> fold_params (List.combine f.f_param (fst f.f_ty))
  |> fold_block entry
  |> fold_lbl_blocks bs
  

(* no layout ---------------------------------------------------------------- *)
(* This register allocation strategy puts all uids into stack
   slots. It does not use liveness information.  
*)
let insn_assigns : Ll.insn -> bool = function
  | Ll.Call (Ll.Void, _, _) | Ll.Store _ -> false
  | _ -> true

let no_reg_layout (f:Ll.fdecl) (_:liveness) : layout =
  let lo, n_stk = 
    fold_fdecl
      (fun (lo, n) (x, _) -> (x, Alloc.LStk (- (n + 1)))::lo, n + 1)
      (fun (lo, n) l -> (l, Alloc.LLbl (Platform.mangle l))::lo, n)
      (fun (lo, n) (x, i) ->
        if insn_assigns i 
        then (x, Alloc.LStk (- (n + 1)))::lo, n + 1
        else (x, Alloc.LVoid)::lo, n)
      (fun a _ -> a)
      ([], 0) f in
  { uid_loc = (fun x -> List.assoc x lo)
  ; spill_bytes = 8 * n_stk
  }

(* greedy layout ------------------------------------------------------------ *)
(* This example register allocation strategy puts the first few uids in 
   available registers and spills the rest. It uses liveness information to
   recycle available registers when their current value becomes dead.

   There is a corner case where we might have to try to allocate a location
   but there is a live variable who's location is unknown!  (This can happen
   in a loop... see gcd_euclidean.ll for an example.)  In that case, we 
   should just spill to avoid conflicts.
*)

let greedy_layout (f:Ll.fdecl) (live:liveness) : layout =
  let n_arg = ref 0 in
  let n_spill = ref 0 in

  let spill () = (incr n_spill; Alloc.LStk (- !n_spill)) in
  
  (* Allocates a destination location for an incoming function parameter.
     Corner case: argument 3, in Rcx occupies a register used for other
     purposes by the compiler.  We therefore always spill it.
  *)
  let alloc_arg () =
    let res =
      match arg_loc !n_arg with
      | Alloc.LReg Rcx -> spill ()
      | x -> x
    in
    incr n_arg; res
  in
  (* The available palette of registers.  Excludes Rax and Rcx *)
  let pal = LocSet.(caller_save 
                    |> remove (Alloc.LReg Rax)
                    |> remove (Alloc.LReg Rcx)                       
                   )
  in

  (* Allocates a uid greedily based on liveness information *)
  let allocate lo uid =
    let loc =
    try
      let used_locs =
        UidSet.fold (fun y -> LocSet.add (List.assoc y lo)) (live.live_in uid) LocSet.empty
      in
      let available_locs = LocSet.diff pal used_locs in
      LocSet.choose available_locs
    with
    | Not_found -> spill ()
    in
    Platform.verb @@ Printf.sprintf "allocated: %s <- %s\n" (Alloc.str_loc loc) uid; loc
  in

  let lo =
    fold_fdecl
      (fun lo (x, _) -> (x, alloc_arg())::lo)
      (fun lo l -> (l, Alloc.LLbl (Platform.mangle l))::lo)
      (fun lo (x, i) ->
        if insn_assigns i 
        then (x, allocate lo x)::lo
        else (x, Alloc.LVoid)::lo)
      (fun lo _ -> lo)
      [] f in
  { uid_loc = (fun x -> List.assoc x lo)
  ; spill_bytes = 8 * !n_spill
  }


(* better register allocation ----------------------------------------------- *)
(* TASK: Implement a (correct) register allocation strategy that
   outperforms the greedy layout strategy given above, assuming that
   the liveness information is calculated using the dataflow analysis
   from liveness.ml.  

   Your implementation does _not_ necessarily have to do full-blown 
   coalescing graph coloring as described in lecture.  You may choose 
   a simpler strategy.  In particular, a non-coalescing graph coloring 
   algorithm that uses some simple preference heuristics should be 
   able to beat the greedy algorithm.

   To measure the effectiveness of your strategy, our testing infrastructure 
   uses a simple heuristic to compare it with the 'greedy' strategy given above.
   
   QUALITY HEURISTIC:
   The 'quality score' of a register assignment for an x86 program is based
   on two things: 
     - the total number of memory accesses, which is the sum of:
          - the number of Ind2 and Ind3 operands 
          - the number of Push and Pop instructions

     - size(p) the total number of instructions in the x86 program

   Your goal for register allocation should be to minimize the number of 
   memory operations and, secondarily, the overall size of the program.

   registers.ml provides some helper functions that you can use to 
   get the size and total number of memory operations in a program.  It 
   also provides a function that computes a histogram of the register usage,
   which can be helpful when testing your register allocator.

   To see whether your register assignment is better than the greedy one,
   we check:
      if #mem_ops(yours) < #mem_ops(greedy)  then yours is better
     otherwise if size(yours) < size(greedy) then yours is better
     otherwise greedy wins.

   Hints:
    - The Datastructures file provides a UidMap that can be used to 
      create your interference graph.

    - It may be useful to understand how this version of the compiler
      deals with function calls (see compile_pmov) and what the 
      greedy allocator does.

    - The compiler uses Rax and Rcx in its code generation, so they
      are _not_ generally available for your allocator to use.

      . other caller_save registers are freely available

      . if you want to use callee_save registers you might have to 
        adjust the code generated by compile_fdecl to save/restore them.
*)

let stage = Option.value (Option.bind (Sys.getenv_opt "HW6_STAGE") int_of_string_opt) ~default:6
let colored_layout ranked (f:Ll.fdecl) (live:liveness) : layout =
  let open Alloc in
  let slots = ref 0 in
  let spill () = incr slots; LStk (- !slots) in
  let palette = LocSet.(caller_save |> remove (LReg Rax) |> remove (LReg Rcx)) in
  (* Record both directions, including uses across back edges. *)
  let edges = Hashtbl.create 64 in
  let neighbors x = Option.value (Hashtbl.find_opt edges x) ~default:UidSet.empty in
  let connect x y = Hashtbl.replace edges x (UidSet.add y (neighbors x)) in
  fold_fdecl (fun () _ -> ()) (fun () _ -> ())
    (fun () (x,i) -> if insn_assigns i then
      UidSet.iter (fun y -> connect x y; connect y x) (live.live_out x))
    (fun () _ -> ()) () f;
  let locations = Hashtbl.create 64 in
  let assign = Hashtbl.replace locations in
  List.iteri (fun n x -> assign x (match arg_loc n with
    | LReg Rcx -> spill () | loc -> loc)) f.f_param;
  let allocate () (x,i) =
    if not (insn_assigns i) then assign x LVoid else
    let free = UidSet.fold (fun y s -> match Hashtbl.find_opt locations y with
      | Some loc -> LocSet.remove loc s | None -> s) (neighbors x) palette in
    let preferred = match i with
      | Ll.Binop (_,_,Id y,_) | Bitcast (_,Id y,_) -> Hashtbl.find_opt locations y
      | _ -> None in
    assign x (match preferred with
      | Some loc when LocSet.mem loc free -> loc
      | _ when not (LocSet.is_empty free) -> LocSet.choose free
      | _ when ranked ->
        let rec reuse n =
          if n > !slots then spill () else
          if UidSet.exists (fun y -> Hashtbl.find_opt locations y = Some (LStk (-n)))
              (neighbors x) then reuse (n+1) else LStk (-n)
        in reuse 1
      | _ -> spill ())
  in
  let uses = Hashtbl.create 32 in
  let count x = Option.value (Hashtbl.find_opt uses x) ~default:0 in
  let work = fold_fdecl (fun a _ -> a)
    (fun a l -> assign l (LLbl (Platform.mangle l)); a)
    (fun a ((_,i) as pair) ->
      UidSet.iter (fun x -> Hashtbl.replace uses x (1+count x)) (Liveness.insn_uses i);
      pair::a) (fun a _ -> a) [] f |> List.rev in
  let priority (x,_) = float (count x) /. float (1 + UidSet.cardinal (neighbors x)) in
  List.iter (allocate ()) (if ranked then List.stable_sort
    (fun a b -> Float.compare (priority b) (priority a)) work else work);
  {uid_loc = Hashtbl.find locations; spill_bytes = 8 * !slots}

let better_layout = colored_layout false



(* register allocation options ---------------------------------------------- *)
(* A trivial liveness analysis that conservatively says that every defined
   uid is live across every edge. *)
let trivial_liveness (f:Ll.fdecl) : liveness =
  let s = 
    fold_fdecl
      (fun s (x, _) -> UidSet.add x s)
      (fun s _ -> s)
      (fun s (x, i) -> if insn_assigns i then UidSet.add x s else s)
      (fun s _ -> s)
      UidSet.empty f in 
  {live_in = (fun _ -> s); live_out = (fun _ -> s)}

let liveness_fn : (Ll.fdecl -> liveness) ref =
  ref trivial_liveness

let layout_fn : (Ll.fdecl -> liveness -> layout) ref =
  ref no_reg_layout

(* Consistency check for layout, i.e., make sure that a layout does not use the
   same location for variables that are live at the same time *)
let check_layout (lay:layout) (live:liveness) (f:Ll.fdecl) =
  (* Check that uid is not allocated to the same location as any uid in s *)
  let check_disjoint uid s =
    let loc = lay.uid_loc uid in
    if loc <> LVoid then
      UidSet.iter
        (fun v -> if v <> uid && loc = (lay.uid_loc v) then
            failwith @@
            Printf.sprintf
              "Invalid layout %s and %s both map to %s"
              uid v (Alloc.str_loc loc))
        s
  in
  UidSet.iter
    (fun x ->
      let live_in = try (live.live_in x) with Not_found -> UidSet.empty in
      UidSet.iter (fun y -> check_disjoint y live_in) live_in)
    (fold_fdecl
       (fun s (x, _) -> UidSet.add x s)
       (fun s _ -> s)
       (fun s (x, i) -> if insn_assigns i then UidSet.add x s else s)
       (fun s _ -> s)
       UidSet.empty f)

let set_liveness name =
  liveness_fn := match name with
  | "trivial" -> trivial_liveness
  | "dataflow" -> Liveness.get_liveness
  | _ -> failwith "impossible arg"

let optimize_layout = ref false
let set_regalloc name =
  optimize_layout := name = "better";
  layout_fn := match name with
  | "none"   -> no_reg_layout
  | "greedy" -> greedy_layout
  | "better" -> better_layout
  | _ -> failwith "impossible arg"

(* Compile a function declaration using the chosen liveness analysis
   and register allocation strategy. *)
let emit_function tdecls g f liveness layout =
  (* 
     Help out students by checking that the layout is correct with 
     respect to liveness.
  *)
  let _ = check_layout layout liveness f in 
  let afdecl = alloc_fdecl layout liveness f in
  [L (Platform.mangle g, true)]
  >@ lift Asm.[ Pushq, [~%Rbp]
              ; Movq,  [~%Rsp; ~%Rbp] ]
  >@ (if layout.spill_bytes <= 0 then [] else
      lift Asm.[ Subq,  [~$(layout.spill_bytes); ~%Rsp] ])
  >@ (compile_fbody tdecls afdecl)

(* Only direct, same-block accesses to private stack slots can be forwarded. *)
let promote_local_slots (f:Ll.fdecl) =
  let open Ll in
  let entry, blocks = f.f_cfg in
  let all = entry :: List.map snd blocks in
  let owners = Hashtbl.create 32 in
  List.iteri (fun n b -> List.iter (function
    | x, Alloca (I64 | I1 | Ptr _) -> Hashtbl.add owners x n
    | _ -> ()) b.insns) all;
  let reject x = Hashtbl.remove owners x in
  let access_block = Hashtbl.create 32 in
  List.iteri (fun n b ->
    List.iter (fun (_,i) ->
      UidSet.iter (fun x -> match i with
        | Load (_,Id p) | Store (_,_,Id p)
          when p=x && Hashtbl.mem owners x &&
            Option.value (Hashtbl.find_opt access_block x) ~default:n = n ->
          Hashtbl.replace access_block x n;
          (match i with Store (_,Id v,_) when v=x -> reject x | _ -> ())
        | _ -> reject x) (Liveness.insn_uses i)) b.insns;
    UidSet.iter reject (Liveness.terminator_uses (snd b.term))) all;
  let values = Hashtbl.create 32 and copies = Hashtbl.create 32 in
  List.iter (fun b -> List.iter (function
    | _,Store (_,v,Id p) when Hashtbl.mem owners p -> Hashtbl.replace values p v
    | x,Load (_,Id p) when Hashtbl.mem owners p ->
      (match Hashtbl.find_opt values p with
       | Some v -> Hashtbl.replace copies x v | None -> reject p)
    | _ -> ()) b.insns) all;
  let rec sub = function
    | Id x as v -> (match Hashtbl.find_opt copies x with
        | Some w -> sub w | None -> v)
    | v -> v in
  let rewrite (x,i) = match i with
    | Alloca _ when Hashtbl.mem owners x -> None
    | Store (_,_,Id p) when Hashtbl.mem owners p -> None
    | Load _ when Hashtbl.mem copies x -> None
    | _ -> Some (x, match i with
      | Binop (o,t,a,b) -> Binop (o,t,sub a,sub b)
      | Icmp (c,t,a,b) -> Icmp (c,t,sub a,sub b)
      | Store (t,v,p) -> Store (t,sub v,sub p)
      | Load (t,p) -> Load (t,sub p)
      | Bitcast (t,v,r) -> Bitcast (t,sub v,r)
      | Call (t,v,args) -> Call (t,sub v,List.map (fun (t,a) -> t,sub a) args)
      | Gep (t,p,xs) -> Gep (t,sub p,List.map sub xs)
      | Alloca _ -> i) in
  let block b =
    let x,t = b.term in
    let term = x, match t with
      | Ret (ty,v) -> Ret (ty,Option.map sub v)
      | Cbr (v,a,b) -> Cbr (sub v,a,b)
      | Br _ -> t in
    {insns=List.filter_map rewrite b.insns; term} in
  {f with f_cfg=block entry,List.map (fun (l,b) -> l,block b) blocks}

let simplify_machine_code stream =
  let rec simplify = function
    | I (Movq,[Reg base;Reg Rax]) :: rest when stage >= 1 ->
      let rec offset n = function
        | I (Addq,[Imm (Lit k);Reg Rax]) :: tail -> offset (Int64.add n k) tail
        | tail -> n,tail in
      let n,tail = offset 0L rest in
      (match tail with
       | I (Movq,[Reg Rax;Reg dst]) :: more
         when rest != tail && base <> Rax && dst <> Rax && Int64.of_int32 (Int64.to_int32 n) = n ->
         let addr = Ind3 (Lit n,base) in
         (match more with
          | I (Movq,[Ind2 p;Reg d]) :: xs when stage >= 2 && p=dst && d=dst ->
            I (Movq,[addr;Reg d]) :: simplify xs
          | _ when n=0L && dst=base -> simplify more
          | _ -> I (if n=0L then Movq,[Reg base;Reg dst] else Leaq,[addr;Reg dst]) :: simplify more)
       | _ -> I (Movq,[Reg base;Reg Rax]) :: simplify rest)
    | I (Movq,[Imm (Lit n) as v; Reg Rax]) ::
      I (Movq,[Reg p; Reg Rcx]) ::
      I (Movq,[Reg Rax; Ind2 Rcx]) :: rest
      when p <> Rax && Int64.of_int32 (Int64.to_int32 n) = n ->
        I (Movq,[v;Ind2 p]) :: simplify rest
    | h::t -> h :: simplify t
    | [] -> [] in
  List.rev (simplify (List.rev stream))

(* Keep the ABI's eight-byte alignment adjustment for non-leaf calls. *)
let omit_frame stream =
  let open X86 in
  let uses_frame = function
    | I (_,ops) -> List.exists (function
        | Reg Rbp | Ind2 Rbp | Ind3 (_,Rbp) -> true | _ -> false) ops
    | _ -> false in
  let calls = List.exists (function I (Callq,_) -> true | _ -> false) stream in
  let adjust op = if calls then [I (op,[Imm (Lit 8L);Reg Rsp])] else [] in
  let rec body = function
    | I (Movq,[Reg Rbp;Reg Rsp]) :: I (Popq,[Reg Rbp]) :: I (Retq,[]) :: rest ->
      adjust Addq @ (I (Retq,[]) :: body rest)
    | h::t -> h :: body t
    | [] -> [] in
  match List.rev stream with
  | label :: I (Pushq,[Reg Rbp]) :: I (Movq,[Reg Rsp;Reg Rbp]) :: rest ->
    let result = body rest in
    if List.exists uses_frame result then stream
    else List.rev (label :: (adjust Subq @ result))
  | _ -> stream

(* Trace a bounded, statically determined path through a small leaf function.
   Private scalar slots exist only in the interpreter. Never expose their addresses. *)
let unroll_small_loops (f:Ll.fdecl) =
  let open Ll in
  let entry, blocks = f.f_cfg in
  let exception Stop in
  let slots = Hashtbl.create 8 and env = Hashtbl.create 32 in
  let output = ref [] and fuel = ref 256 and repeated = ref false in
  let visited = Hashtbl.create 8 in
  let tick () = decr fuel; if !fuel < 0 then raise Stop in
  let fresh () =
    let name = "__trace" ^ string_of_int !fuel in
    if List.mem name f.f_param then raise Stop;
    name in
  let read = function
    | Id x when Hashtbl.mem slots x -> raise Stop
    | Id x -> Hashtbl.find env x
    | v -> v in
  let step (x,i) =
    tick ();
    let bind v = Hashtbl.replace env x v in
    let emit i =
      let y = fresh () in
      output := (y,i) :: !output;
      bind (Id y) in
    match i with
    | Alloca I64 -> Hashtbl.replace slots x None
    | Load (_,Id p) when Hashtbl.mem slots p ->
      (match Hashtbl.find slots p with Some v -> bind v | None -> raise Stop)
    | Store (_,v,Id p) when Hashtbl.mem slots p ->
      Hashtbl.replace slots p (Some (read v))
    | Load (t,p) -> emit (Load (t,read p))
    | Store (t,v,p) -> emit (Store (t,read v,read p))
    | Gep (t,p,xs) -> emit (Gep (t,read p,List.map read xs))
    | Binop ((Add|Sub as op),I64,a,b) ->
      (match read a,read b with
       | Const m,Const n -> bind (Const ((if op=Add then Int64.add else Int64.sub) m n))
       | a,b -> emit (Binop (op,I64,a,b)))
    | Binop (op,t,a,b) -> emit (Binop (op,t,read a,read b))
    | Icmp (Slt,I64,a,b) ->
      (match read a,read b with
       | Const m,Const n -> bind (Const (if m<n then 1L else 0L))
       | _ -> raise Stop)
    | _ -> raise Stop in
  let rec walk b =
    tick ();
    List.iter step b.insns;
    match snd b.term with
    | Ret (t,v) ->
      if not !repeated || List.length !output > 96 then raise Stop;
      tick ();
      let term = fresh (), Ret (t,Option.map read v) in
      {f with f_cfg=({insns=List.rev !output;term},[])}
    | Br l -> jump l
    | Cbr (v,a,b) -> (match read v with
        | Const 0L -> jump b | Const 1L -> jump a | _ -> raise Stop)
  and jump l =
    if Hashtbl.mem visited l then repeated := true;
    Hashtbl.replace visited l ();
    walk (List.assoc l blocks) in
  List.iter (fun x -> Hashtbl.add env x (Id x)) f.f_param;
  try walk entry with Stop | Not_found -> f

let scalar_passes functions (f:Ll.fdecl) =
  let open Ll in
  let entry,blocks = f.f_cfg in
  let inline = function
    | Call (_,Gid g,args) as call when stage >= 6 ->
      (match List.assoc_opt g functions with
       | Some {f_param=ps; f_cfg=({insns=[u,Binop (op,t,a,b)];term=_,Ret (_,Some (Id v))},[]);_}
          when u=v && List.length ps=List.length args ->
         let bindings = List.combine ps (List.map snd args) in
         let arg = function Id x -> List.assoc x bindings | x -> x in
         Binop (op,t,arg a,arg b)
       | _ -> call)
    | i -> i in
  let aliases = Hashtbl.create 16 in
  let collect b =
    let seen = Hashtbl.create 16 in
    let keep (x,i) = match i with
      | Binop _ | Icmp _ | Gep _ | Bitcast _ ->
        (match Hashtbl.find_opt seen i with
         | Some y -> Hashtbl.add aliases x (Id y); false
         | None -> Hashtbl.add seen i x; true)
      | _ -> true in
    {b with insns=List.filter keep (List.map (fun (x,i) -> x,inline i) b.insns)} in
  let entry = collect entry in
  let blocks = List.map (fun (l,b) -> l,collect b) blocks in
  let sub = function Id x as v -> Option.value (Hashtbl.find_opt aliases x) ~default:v | v -> v in
  let rewrite (x,i) = x,match i with
    | Binop (op,t,a,b) -> Binop (op,t,sub a,sub b)
    | Icmp (c,t,a,b) -> Icmp (c,t,sub a,sub b)
    | Load (t,a) -> Load (t,sub a)
    | Store (t,a,b) -> Store (t,sub a,sub b)
    | Bitcast (t,a,r) -> Bitcast (t,sub a,r)
    | Gep (t,a,xs) -> Gep (t,sub a,List.map sub xs)
    | Call (t,g,args) -> Call (t,sub g,List.map (fun (ty,a) -> ty,sub a) args)
    | Alloca _ -> i in
  let update b =
    let u,t = b.term in
    let term = u,match t with Ret (ty,v) -> Ret (ty,Option.map sub v)
      | Cbr (v,a,b) -> Cbr (sub v,a,b) | Br _ -> t in
    {insns=List.map rewrite b.insns;term} in
  let entry = update entry in
  let hoisted = ref [] in
  let cyclic start =
    let rec visit seen l =
      if List.mem l seen then l=start else
      let next = visit (l::seen) in
      match snd (List.assoc l blocks).term with
      | Br a -> next a | Cbr (_,a,b) -> next a || next b | _ -> false
    in visit [] start in
  let move (l,b) =
    let b = update b in
    let fixed = function Const _ -> true | Id x -> List.mem x f.f_param | _ -> false in
    let invariant = function
      | _,Binop ((Add|Sub|Mul|And|Or|Xor),I64,a,b) -> fixed a && fixed b
      | _ -> false in
    if stage < 5 || not (List.exists invariant b.insns && cyclic l) then l,b else
    let outside,inside = List.partition invariant b.insns in
    hoisted := outside @ !hoisted;
    l,{b with insns=inside} in
  let blocks = List.map move blocks in
  {f with f_cfg=({entry with insns=entry.insns @ !hoisted},blocks)}

let compile_fdecl tdecls g f =
  let emit f =
    let live = !liveness_fn f in
    let build alloc = emit_function tdecls g f live (alloc f live) in
    let code = build !layout_fn in
    if not !optimize_layout then code else
    let score stream =
      let p = prog_of_x86stream stream in
      Registers.memop_of_prog p, snd (Registers.histogram_of_prog p) in
    let alt = build greedy_layout in
    let dynamic = fold_fdecl (fun b _ -> b) (fun b _ -> b)
      (fun b -> function _,Ll.Alloca _ -> true | _ -> b)
      (fun b _ -> b) false f in
    let simplify code =
      let code = simplify_machine_code code in
      if dynamic || List.exists (function
        | I (Subq,[_;Reg Rsp]) -> true | _ -> false) code then code
      else omit_frame code in
    let code = simplify code and alt = simplify alt in
    let choose a b = if score b < score a then b else a in
    let best = choose code alt in
    if stage >= 3 then choose best (simplify (build (colored_layout true))) else best in
  if !optimize_layout then emit (promote_local_slots (unroll_small_loops f)) else emit f

(* compile_gdecl ------------------------------------------------------------ *)

let rec compile_ginit = function
  | GNull      -> [Quad (Lit 0L)]
  | GGid gid   -> [Quad (Lbl (Platform.mangle gid))]
  | GInt c     -> [Quad (Lit c)]
  | GString s  -> [Asciz s]
  | GArray gs 
  | GStruct gs -> List.(flatten @@ map compile_gdecl gs)
  | GBitcast (t1,g,t2) -> compile_ginit g

and compile_gdecl (_, g) = compile_ginit g

(* compile_prog ------------------------------------------------------------- *)

let compile_prog {tdecls; gdecls; fdecls} : X86.prog =
  let g = fun (lbl, gdecl) ->
    Asm.data (Platform.mangle lbl) (compile_gdecl gdecl)
  in

  let f = fun (name, fdecl) ->
    let fdecl = if !optimize_layout && stage >= 4 then scalar_passes fdecls fdecl else fdecl in
    prog_of_x86stream @@ compile_fdecl tdecls name fdecl
  in
  (List.map g gdecls)
  @ List.(flatten @@ map f fdecls)
