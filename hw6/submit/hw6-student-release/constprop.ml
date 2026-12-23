open Ll
open Datastructures

(* The lattice of symbolic constants ---------------------------------------- *)
module SymConst =
  struct
    type t = NonConst           (* Uid may take on multiple values at runtime *)
           | Const of int64     (* Uid will always evaluate to const i64 or i1 *)
           | UndefConst         (* Uid is not defined at the point *)

    let compare (a:t) (b:t) =
      match a, b with
      | (Const i, Const j) -> Int64.compare i j
      | (NonConst, NonConst) | (UndefConst, UndefConst) -> 0
      | (NonConst, _) | (_, UndefConst) -> 1
      | (UndefConst, _) | (_, NonConst) -> -1

    let to_string : t -> string = function
      | NonConst -> "NonConst"
      | Const i -> Printf.sprintf "Const (%LdL)" i
      | UndefConst -> "UndefConst"

    
  end

(* The analysis computes, at each program point, which UIDs in scope will evaluate 
   to integer constants *)
type fact = SymConst.t UidM.t



(* flow function across Ll instructions ------------------------------------- *)
(* - Uid of a binop or icmp with const arguments is constant-out with
     result that is computed statically (see the Int64 module)
   - Uid of a binop or icmp with an UndefConst argument is UndefConst-out
   - Uid of a binop or icmp with an NonConst argument is NonConst-out
   - Uid of stores and void calls are UndefConst-out
   - Uid of all other instructions are NonConst-out
 *)
let insn_flow (u,i:uid * insn) (d:fact) : fact =
  let value : operand -> SymConst.t = function
    | Const n -> SymConst.Const n
    | Id x -> Option.value (UidM.find_opt x d) ~default:SymConst.UndefConst
    | _ -> SymConst.NonConst in
  let open SymConst in
  let eval f x y = match value x, value y with
    | NonConst,_ | _,NonConst -> NonConst
    | UndefConst,_ | _,UndefConst -> UndefConst
    | Const a,Const b -> Const (f a b) in
  let shift f a b = f a (Int64.to_int b land 63) in
  let binary = function
    | Add -> Int64.add | Sub -> Int64.sub | Mul -> Int64.mul
    | Shl -> shift Int64.shift_left | Lshr -> shift Int64.shift_right_logical
    | Ashr -> shift Int64.shift_right
    | And -> Int64.logand | Or -> Int64.logor | Xor -> Int64.logxor in
  let test c a b =
    if (match c with Eq -> a=b | Ne -> a<>b | Slt -> a<b | Sle -> a<=b
      | Sgt -> a>b | Sge -> a>=b) then 1L else 0L in
  match i with
  | Binop (op,_,x,y) -> UidM.add u (eval (binary op) x y) d
  | Icmp (c,_,x,y) -> UidM.add u (eval (test c) x y) d
  | Store _ | Call (Void,_,_) -> UidM.remove u d
  | _ -> UidM.add u NonConst d

(* The flow function across terminators is trivial: they never change const info *)
let terminator_flow (t:terminator) (d:fact) : fact = d

(* module for instantiating the generic framework --------------------------- *)
module Fact =
  struct
    type t = fact
    let forwards = true

    let insn_flow = insn_flow
    let terminator_flow = terminator_flow
    
    let normalize : fact -> fact = 
      UidM.filter (fun _ v -> v != SymConst.UndefConst)

    let compare (d:fact) (e:fact) : int  = 
      UidM.compare SymConst.compare (normalize d) (normalize e)

    let to_string : fact -> string =
      UidM.to_string (fun _ v -> SymConst.to_string v)

    (* The constprop analysis should take the meet over predecessors to compute the
       flow into a node. You may find the UidM.merge function useful *)
    let combine (ds:fact list) : fact = 
      let open SymConst in
      let join _ a b = Some (match a,b with
        | UndefConst,x | x,UndefConst -> x
        | Const x,Const y when x=y -> a
        | _ -> NonConst) in
      List.fold_left (UidM.union join) UidM.empty ds
  end

(* instantiate the general framework ---------------------------------------- *)
module Graph = Cfg.AsGraph (Fact)
module Solver = Solver.Make (Fact) (Graph)

(* expose a top-level analysis operation ------------------------------------ *)
let analyze (g:Cfg.t) : Graph.t =
  (* the analysis starts with every node set to bottom (the map of every uid 
     in the function to UndefConst *)
  let init l = UidM.empty in

  (* the flow into the entry node should indicate that any parameter to the
     function is not a constant *)
  let cp_in = List.fold_right 
    (fun (u,_) -> UidM.add u SymConst.NonConst)
    g.Cfg.args UidM.empty 
  in
  let fg = Graph.of_cfg init cp_in g in
  Solver.solve fg


(* run constant propagation on a cfg given analysis results ----------------- *)
(* HINT: your cp_block implementation will probably rely on several helper 
   functions.                                                                 *)
let run (cg:Graph.t) (cfg:Cfg.t) : Cfg.t =
  let open SymConst in
  

  let cp_block (l:Ll.lbl) (cfg:Cfg.t) : Cfg.t =
    let b = Cfg.block cfg l in
    let cb = Graph.uid_out cg l in
    let subst u = function
      | Id x as old -> (match UidM.find_opt x (cb u) with
        | Some (Const n) -> Ll.Const n | _ -> old)
      | x -> x in
    let rewrite (u,i) =
      let s = subst u in
      u, match i with
      | Binop (o,t,x,y) -> Binop (o,t,s x,s y)
      | Icmp (c,t,x,y) -> Icmp (c,t,s x,s y)
      | Store (t,x,p) -> Store (t,s x,s p)
      | Load (t,p) -> Load (t,s p)
      | Bitcast (t,x,r) -> Bitcast (t,s x,r)
      | Call (t,f,args) -> Call (t,s f,List.map (fun (t,x) -> t,s x) args)
      | Gep (t,p,xs) -> Gep (t,s p,List.map s xs)
      | Alloca _ -> i in
    let u,t = b.term in
    let term = u, match t with
      | Ret (ty,x) -> Ret (ty,Option.map (subst u) x)
      | Cbr (x,a,b) -> Cbr (subst u x,a,b)
      | Br _ -> t in
    Cfg.add_block l {insns=List.map rewrite b.insns; term} cfg
  in

  LblS.fold cp_block (Cfg.nodes cfg) cfg
