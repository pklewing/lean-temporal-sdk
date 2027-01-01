import Temporal.Machine

/-!
# Theorems about the interpreter

Properties of `Temporal.Machine` that every run relies on, proved about the
functions the worker executes:

1. **Starts, then at most one final command.** One `advance` issues commands
   that start or cancel operations, patch markers and upserts of search
   attributes and memo, and a final command (complete, fail, close as
   cancelled, or continue as new) exactly when the run ends
   (`advance_shape`).
2. **Issued commands match pending operations.** Every operation a run has
   started is, exactly once, either pending or resolved, and the operations
   started so far are numbered `1, 2, …` (`Inv`). Starting operations,
   recording outcomes, and whole activations keep this
   (`Inv.advance`, `Inv.record`, `activate_inv`, `activate_first_inv`);
   numbers strictly increase below 2³² (`Ladder.strictly_increasing`), and an
   activation's own commands continue the numbering (`activate_ladder`).
3. **Messages change only the workflow's state.** Signals and updates leave
   started and resolved operations as they were (`applySignal_books`,
   `applyUpdate_books`), so the invariant holds through them, and a rejected
   update leaves the whole run unchanged (`applyUpdate_rejected`). Query
   answers and update responses carry no sequence numbers.
4. **Cancellation.** Cancelling keeps the bookkeeping (`cancelOp_books`,
   `deliverCancel_books`); a cancelled timer resolves at once as cancelled
   (`cancelOp_timer`); a cancel request is delivered once
   (`deliverCancel_delivered`); after a request, ending with a cancellation
   closes the workflow as Canceled, and without one it fails as before
   (`endCmd_canceled`, `endCmd_not_requested`).
5. **Replay after eviction.** An eviction drops the run's state, whatever it
   was; replaying the run's activations from history then yields exactly the
   completions of the original run (`replay_after_eviction`). The completions
   depend only on run id, jobs and the activation's `Tick` (time, history
   length and size, continue-as-new suggestion, and whether it replays)
   (`activate_congr`). The replay flag matters only to `Wf.patched`: a run
   that patches sees, when replayed, the flag set and `notify_has_patch` jobs
   for the markers its first pass wrote. That those answer `Wf.patched` as the
   first pass did is Core's patch protocol, checked by replay tests rather
   than proved here.
6. **Patches.** A patch is decided once per run (`advance_patch_memo`): in an
   activation that does not replay it is taken and writes its marker
   (`advance_patch_new`); when replaying, it is taken exactly when the
   history holds the marker. Markers carry no sequence number and end
   nothing, so 1–4 hold for patching workflows.
7. **Local activities.** A call keeps the handle of its first attempt until
   its outcome. A backoff from Core becomes a timer (`retryOne_backoff`) and,
   once it fires, a new attempt that carries Core's attempt number, first
   schedule time and origin (`retryOne_retry`); each gets the next sequence
   number and is pending until resolved, so 2 holds through resolutions,
   backoffs and the retry step (`Inv.resolveActivity`, `Inv.fireTimer`,
   `Inv.retryLocals`, `activate_inv`). Cancelled between attempts, a call
   ends at once and its timer is cancelled (`cancelOp_local_sleeping`);
   cancellation keeps the books (`cancelOp_books`).
-/

namespace Temporal.Machine

open coresdk.workflow_activation (WorkflowActivation WorkflowActivationJob)
open coresdk.workflow_commands (WorkflowCommand)
open coresdk.workflow_completion (WorkflowActivationCompletion)

/-- Sequence number of a command that starts something: a timer, an
activity, a local activity attempt or a child workflow; `none` for others. -/
def seqOf (c : WorkflowCommand) : Option UInt32 :=
  match c.variant with
  | some (.start_timer t) => some t.seq
  | some (.schedule_activity a) => some a.seq
  | some (.schedule_local_activity a) => some a.seq
  | some (.start_child_workflow_execution c) => some c.seq
  | _ => none

theorem seqOf_opCmd (env : Env) (seq : UInt32) (op : Op) : seqOf (opCmd env seq op) = some seq := by
  cases op <;> rfl

/-- Sequence numbers of the timer and activity commands in `cmds`, in order. -/
def seqs (cmds : Array WorkflowCommand) : List UInt32 := cmds.toList.filterMap seqOf

theorem seqs_append (a b : Array WorkflowCommand) : seqs (a ++ b) = seqs a ++ seqs b := by
  simp [seqs, List.filterMap_append]

theorem seqs_opCmd (env : Env) (seq : UInt32) (op : Op) (cmds : Array WorkflowCommand) :
    seqs (#[opCmd env seq op] ++ cmds) = seq :: seqs cmds := by
  rw [seqs_append]; simp [seqs, seqOf_opCmd]

/-! ## Starts, then at most one final command -/

/-- Commands that end a run: complete, fail, close as cancelled, or continue
as new. -/
def isFinal (c : WorkflowCommand) : Bool :=
  match c.variant with
  | some (.complete_workflow_execution _) => true
  | some (.fail_workflow_execution _) => true
  | some (.cancel_workflow_execution _) => true
  | some (.continue_as_new_workflow_execution _) => true
  | _ => false

theorem isFinal_opCmd (env : Env) (seq : UInt32) (op : Op) : isFinal (opCmd env seq op) = false := by
  cases op <;> rfl

theorem isFinal_endCmd (c : Ctx) (f : Failure) : isFinal (endCmd c f) = true := by
  unfold endCmd; split <;> rfl

/-! ### Cancelling operations -/

/-- What cancelling does: the counter stays, every operation is still exactly
once pending or resolved (a cancelled timer moves to resolved), and the
commands start nothing and end nothing. -/
def CancelBooks (c c' : Ctx) (cmds : Array WorkflowCommand) : Prop :=
  c'.nextSeq = c.nextSeq ∧
  (c'.pending ++ c'.done.map Prod.fst).Perm (c.pending ++ c.done.map Prod.fst) ∧
  seqs cmds = [] ∧ ∀ x ∈ cmds.toList, isFinal x = false

theorem CancelBooks.refl (c : Ctx) : CancelBooks c c #[] := ⟨rfl, .refl _, rfl, by simp⟩

theorem CancelBooks.trans {c₁ c₂ c₃ : Ctx} {a b : Array WorkflowCommand}
    (h₁ : CancelBooks c₁ c₂ a) (h₂ : CancelBooks c₂ c₃ b) : CancelBooks c₁ c₃ (a ++ b) := by
  refine ⟨h₂.1.trans h₁.1, h₂.2.1.trans h₁.2.1, by rw [seqs_append, h₁.2.2.1, h₂.2.2.1]; rfl, ?_⟩
  intro x hx
  simp only [Array.toList_append, List.mem_append] at hx
  rcases hx with hx | hx
  · exact h₁.2.2.2 x hx
  · exact h₂.2.2.2 x hx

/-- Moving `seq` from pending to resolved keeps every operation exactly once. -/
theorem perm_resolve {pending : List UInt32} {done : List (UInt32 × Outcome)} {seq : UInt32}
    (r : Outcome) (hm : seq ∈ pending) :
    (pending.erase seq ++ (done ++ [(seq, r)]).map Prod.fst).Perm (pending ++ done.map Prod.fst) := by
  simp only [List.map_append, List.map_cons, List.map_nil]
  have h₁ : List.Perm ((pending.erase seq ++ done.map Prod.fst) ++ [seq])
      (seq :: (pending.erase seq ++ done.map Prod.fst)) := List.perm_append_comm
  have h₂ : List.Perm ((seq :: pending.erase seq) ++ done.map Prod.fst)
      (pending ++ done.map Prod.fst) := (List.perm_cons_erase hm).symm.append_right _
  rw [← List.append_assoc]
  exact h₁.trans h₂

/-- Resolving an operation (if pending) keeps the books. -/
theorem resolve_books (c : Ctx) (seq : UInt32) (r : Outcome) :
    CancelBooks c (c.resolve seq r) #[] := by
  unfold Ctx.resolve
  split
  · rename_i hc
    exact ⟨rfl, perm_resolve _ (by simpa using hc), rfl, by simp⟩
  · exact CancelBooks.refl c

theorem resolve2_books (c : Ctx) (a b : UInt32) (r r' : Outcome) :
    CancelBooks c ((c.resolve a r).resolve b r') #[] := by
  have h := (resolve_books c a r).trans (resolve_books (c.resolve a r) b r')
  exact h

theorem resolve_cancelDelivered (c : Ctx) (seq : UInt32) (r : Outcome) :
    (c.resolve seq r).cancelDelivered = c.cancelDelivered := by
  unfold Ctx.resolve; split <;> rfl

theorem cancelOp_books (c : Ctx) (seq : UInt32) :
    CancelBooks c (cancelOp c seq).1 (cancelOp c seq).2 := by
  unfold cancelOp
  split
  · rename_i hc
    have hm : seq ∈ c.pending := by simp at hc; exact hc.1
    split
    · exact ⟨rfl, perm_resolve _ hm, rfl, by simp [cancelTimerCmd, isFinal]⟩
    · exact ⟨rfl, .refl _, rfl, by simp [cancelActivityCmd, isFinal]⟩
    · exact ⟨rfl, .refl _, rfl, by simp [cancelChildCmd, isFinal]⟩
    · split
      · exact ⟨rfl, .refl _, rfl, by simp [cancelLocalActivityCmd, isFinal]⟩
      · exact ⟨(resolve2_books _ _ _ _ _).1, (resolve2_books _ _ _ _ _).2.1, rfl,
          by simp [cancelTimerCmd, isFinal]⟩
      · exact resolve_books c seq localCancelled
      · exact CancelBooks.refl c
    · exact CancelBooks.refl c
  · exact CancelBooks.refl c

theorem cancelAll_books (c : Ctx) (l : List UInt32) :
    CancelBooks c (cancelAll c l).1 (cancelAll c l).2 := by
  induction l generalizing c with
  | nil => exact CancelBooks.refl c
  | cons seq rest ih => exact (cancelOp_books c seq).trans (ih _)

theorem deliverCancel_books (c : Ctx) : CancelBooks c (deliverCancel c).1 (deliverCancel c).2 :=
  cancelAll_books { c with cancelDelivered := true } c.pending

/-- **A cancelled timer resolves at once**, as cancelled: Core sends no
resolution for it. -/
theorem cancelOp_timer (c : Ctx) (seq : UInt32) (hp : seq ∈ c.pending) (hc : seq ∉ c.cancelling)
    (hk : c.kinds.lookup seq = some .timer) :
    cancelOp c seq = ({ c with pending := c.pending.erase seq,
                               done := c.done ++ [(seq, .error (.canceled "Timer canceled"))] },
                      #[cancelTimerCmd seq]) := by
  unfold cancelOp
  rw [if_pos (by simp [hp, hc]), hk]

/-- A cancel request is delivered once: afterwards it is no longer due. -/
theorem deliverCancel_delivered (c : Ctx) : (deliverCancel c).1.cancelDue = false := by
  suffices ∀ (d : Ctx) l, d.cancelDelivered = true → (cancelAll d l).1.cancelDelivered = true by
    simp [Ctx.cancelDue, deliverCancel, this { c with cancelDelivered := true } c.pending rfl]
  intro d l hd
  induction l generalizing d with
  | nil => exact hd
  | cons seq rest ih =>
    apply ih
    unfold cancelOp
    split
    · split
      · exact hd
      · exact hd
      · exact hd
      · split
        · exact hd
        · simp only [resolve_cancelDelivered]; exact hd
        · simp only [resolve_cancelDelivered]; exact hd
        · exact hd
      · exact hd
    · exact hd

/-- **After a cancel request, a cancellation closes the workflow as Canceled.** -/
theorem endCmd_canceled (c : Ctx) (f : Failure) (hr : c.cancelRequested = true)
    (hf : f.isCanceled = true) : endCmd c f = cancelWorkflowCmd := by
  simp [endCmd, hr, hf]

/-- Without a cancel request, any failure fails the workflow, a cancellation too. -/
theorem endCmd_not_requested (c : Ctx) (f : Failure) (hr : c.cancelRequested = false) :
    endCmd c f = failCmd f := by
  simp [endCmd, hr]

section
variable {σ : Type}

theorem advance_start (env : Env) (now : Tick) (c : Ctx) (st : σ) (op : Op)
    (k : Handle → StWf σ Payload) :
    advance env now c st (.start op k) =
      let r := advance env now { c with nextSeq := c.nextSeq + 1, pending := c.pending ++ [c.nextSeq],
                                        kinds := c.kinds ++ [(c.nextSeq, op.kind)],
                                        locals := c.locals ++ localEntry c.nextSeq op }
        st (k ⟨c.nextSeq⟩)
      (r.1, #[opCmd env c.nextSeq op] ++ r.2) :=
  advance.eq_3 ..

theorem advance_await (env : Env) (now : Tick) (c : Ctx) (st : σ) (hs : List Handle) (w : WaitFor)
    (k : List (Handle × Outcome) → StWf σ Payload) :
    advance env now c st (.await hs w k) =
      match ready c hs w with
      | .ok (some rs) => advance env now c st (k rs)
      | .ok none =>
        if c.cancelDue then
          let d := deliverCancel c
          match ready d.1 hs w with
          | .ok (some rs) => let r := advance env now d.1 st (k rs); (r.1, d.2 ++ r.2)
          | _ => (⟨st, .waiting hs w k, d.1⟩, d.2)
        else (⟨st, .waiting hs w k, c⟩, #[])
      | .error msg => (⟨st, .finished, c⟩, #[failCmd (.application msg)]) :=
  advance.eq_4 ..

theorem advance_rand (env : Env) (now : Tick) (c : Ctx) (st : σ) (k : UInt64 → StWf σ Payload) :
    advance env now c st (.rand k) =
      advance env now { c with gen := c.gen.next.2 } st (k c.gen.next.1) :=
  advance.eq_6 ..

theorem advance_waitUntil (env : Env) (now : Tick) (c : Ctx) (st : σ) (cond : σ → Bool)
    (k : Except Failure Unit → StWf σ Payload) :
    advance env now c st (.waitUntil cond k) =
      if cond st then advance env now c st (k (.ok ()))
      else if c.cancelDue then
        let d := deliverCancel c
        let r := advance env now d.1 st (k (.error (.canceled "Workflow canceled")))
        (r.1, d.2 ++ r.2)
      else (⟨st, .condition cond k, c⟩, #[]) :=
  advance.eq_9 ..

theorem advance_cancel (env : Env) (now : Tick) (c : Ctx) (st : σ) (h : Handle) (k : StWf σ Payload) :
    advance env now c st (.cancel h k) =
      let d := cancelOp c h.seq
      let r := advance env now d.1 st k
      (r.1, d.2 ++ r.2) :=
  advance.eq_10 ..

theorem advance_patch (env : Env) (now : Tick) (c : Ctx) (st : σ) (id : String) (dep : Bool)
    (k : Bool → StWf σ Payload) :
    advance env now c st (.patch id dep k) =
      match c.patches.lookup id with
      | some b => advance env now c st (k b)
      | none =>
        let b := !now.replaying || c.notifiedPatches.contains id
        let r := advance env now { c with patches := c.patches ++ [(id, b)] } st (k b)
        if b then (r.1, #[patchCmd id dep] ++ r.2) else r :=
  advance.eq_14 ..

theorem advance_upsert (env : Env) (now : Tick) (c : Ctx) (st : σ) (sa : SearchAttributes) (m : Memo)
    (k : StWf σ Payload) :
    advance env now c st (.upsert sa m k) =
      let r := advance env now { c with info := { c.info with
        searchAttributes := c.info.searchAttributes.merge sa, memo := Fields.merge c.info.memo m } } st k
      (r.1, upsertCmds sa m ++ r.2) :=
  advance.eq_15 ..

theorem upsertCmds_seqs (sa : SearchAttributes) (m : Memo) : seqs (upsertCmds sa m) = [] := by
  unfold upsertCmds; split <;> split <;> rfl

theorem upsertCmds_not_final (sa : SearchAttributes) (m : Memo) :
    ∀ x ∈ (upsertCmds sa m).toList, isFinal x = false := by
  unfold upsertCmds; split <;> split <;> simp [isFinal]

end

/-- Whether the run has ended. -/
def Blocked.isFinished {σ : Type} : Blocked σ → Bool
  | .finished => true
  | .waiting .. => false
  | .condition .. => false

/-- Commands of one `advance`: commands that start or cancel operations, then
a final command exactly when the run has ended. -/
def StartsThenFinal {σ : Type} (r : Run σ × Array WorkflowCommand) : Prop :=
  ∃ ops tail, r.2.toList = ops ++ tail ∧ (∀ c ∈ ops, isFinal c = false) ∧
    ((∃ c, tail = [c] ∧ isFinal c = true ∧ r.1.blocked.isFinished = true) ∨
     (tail = [] ∧ r.1.blocked.isFinished = false))

/-- Commands that end nothing, put in front, keep the shape. -/
theorem StartsThenFinal.prepend {σ : Type} {r : Run σ × Array WorkflowCommand}
    (cmds : Array WorkflowCommand) (hc : ∀ x ∈ cmds.toList, isFinal x = false)
    (h : StartsThenFinal r) : StartsThenFinal (r.1, cmds ++ r.2) := by
  obtain ⟨ops, tail, he, hops, ht⟩ := h
  refine ⟨cmds.toList ++ ops, tail, by simp [he], ?_, ht⟩
  intro x hx
  rcases List.mem_append.mp hx with hx | hx
  · exact hc x hx
  · exact hops x hx

/-- One `advance` issues commands that start or cancel operations and, only
if the run ends, one final command after them. Clock reads, random draws and
awaits that can continue issue nothing; neither does state access or a
condition that holds. -/
theorem advance_shape {σ : Type} (env : Env) (now : Tick) (c : Ctx) (st : σ) (p : StWf σ Payload) :
    StartsThenFinal (advance env now c st p) := by
  induction p generalizing c st with
  | pure v => exact ⟨[], _, rfl, by simp, .inl ⟨_, rfl, rfl, rfl⟩⟩
  | fail m => exact ⟨[], _, rfl, by simp, .inl ⟨_, rfl, isFinal_endCmd c m, rfl⟩⟩
  | start op k ih =>
    rw [advance_start]
    exact StartsThenFinal.prepend _ (by simp [isFinal_opCmd]) (ih _ _ st)
  | await hs w k ih =>
    rw [advance_await]
    split
    · exact ih _ c st
    · split
      · dsimp only
        split
        · exact StartsThenFinal.prepend _ (deliverCancel_books c).2.2.2 (ih _ _ st)
        · exact ⟨(deliverCancel c).2.toList, [], by simp, (deliverCancel_books c).2.2.2, .inr ⟨rfl, rfl⟩⟩
      · exact ⟨[], [], rfl, by simp, .inr ⟨rfl, rfl⟩⟩
    · exact ⟨[], _, rfl, by simp, .inl ⟨_, rfl, rfl, rfl⟩⟩
  | time k ih => exact ih _ c st
  | rand k ih => rw [advance_rand]; exact ih _ _ _
  | getState k ih => exact ih st c st
  | setState st' k ih => exact ih c st'
  | waitUntil cond k ih =>
    rw [advance_waitUntil]
    split
    · exact ih _ c st
    · split
      · exact StartsThenFinal.prepend _ (deliverCancel_books c).2.2.2 (ih _ _ st)
      · exact ⟨[], [], rfl, by simp, .inr ⟨rfl, rfl⟩⟩
  | cancel h k ih =>
    rw [advance_cancel]
    exact StartsThenFinal.prepend _ (cancelOp_books c h.seq).2.2.2 (ih _ st)
  | cancelRequested k ih => exact ih _ c st
  | info k ih => exact ih _ c st
  | continueAsNew can => exact ⟨[], _, rfl, by simp, .inl ⟨_, rfl, rfl, rfl⟩⟩
  | patch id dep k ih =>
    rw [advance_patch]
    split
    · exact ih _ c st
    · dsimp only
      split
      · exact StartsThenFinal.prepend _ (by simp [patchCmd, isFinal]) (ih _ _ st)
      · exact ih _ _ st
  | upsert sa m k ih =>
    rw [advance_upsert]
    exact StartsThenFinal.prepend _ (upsertCmds_not_final sa m) (ih _ st)

/-! ## Issued commands match pending operations -/

/-- `Ladder n l n'`: `l` is `n, n+1, …` (in `UInt32`) and `n'` is one past its
end (`n' = n` for an empty `l`). -/
inductive Ladder : UInt32 → List UInt32 → UInt32 → Prop
  | nil (n : UInt32) : Ladder n [] n
  | cons {n n' : UInt32} {l : List UInt32} : Ladder (n + 1) l n' → Ladder n (n :: l) n'

theorem Ladder.append {n m k : UInt32} {l₁ l₂ : List UInt32}
    (h₁ : Ladder n l₁ m) (h₂ : Ladder m l₂ k) : Ladder n (l₁ ++ l₂) k := by
  induction h₁ with
  | nil => exact h₂
  | cons _ ih => exact .cons (ih h₂)

/-- A ladder that does not wrap around 2³² lists its numbers as consecutive
naturals. -/
theorem Ladder.toNat_eq_range' {n n' : UInt32} {l : List UInt32} (h : Ladder n l n')
    (hw : n.toNat + l.length < 2 ^ 32) : l.map UInt32.toNat = List.range' n.toNat l.length := by
  induction h with
  | nil => rfl
  | @cons n n' l _ ih =>
    simp only [List.length_cons] at hw
    have hn : (n + 1).toNat = n.toNat + 1 := by
      rw [UInt32.toNat_add]; exact Nat.mod_eq_of_lt (by simp; omega)
    rw [List.map_cons, List.length_cons, List.range'_succ, ih (by rw [hn]; omega), hn]

/-- Sequence numbers along a ladder strictly increase, unless they wrap around
2³² (more than four billion timers and activities in one run). -/
theorem Ladder.strictly_increasing {n n' : UInt32} {l : List UInt32} (h : Ladder n l n')
    (hw : n.toNat + l.length < 2 ^ 32) : l.Pairwise (· < ·) := by
  have hr := h.toNat_eq_range' hw
  have hp : (l.map UInt32.toNat).Pairwise (· < ·) := by
    rw [hr]; exact List.pairwise_lt_range'
  rw [List.pairwise_map] at hp
  exact hp.imp fun hab => UInt32.lt_iff_toNat_lt.mpr hab

/-- Inverse of `Ladder.append`: what follows a ladder's prefix is a ladder
from where the prefix ends. -/
theorem Ladder.of_append {a m b : UInt32} {l x : List UInt32}
    (h₁ : Ladder a l m) (h₂ : Ladder a (l ++ x) b) : Ladder m x b := by
  induction h₁ with
  | nil => exact h₂
  | cons _ ih => cases h₂ with
    | cons h => exact ih h

/-- The bookkeeping after one `advance` from `c`: its start commands are
numbered on from the counter, and every operation started so far is, exactly
once, pending or resolved. -/
def AdvanceBooks {σ : Type} (c : Ctx) (r : Run σ × Array WorkflowCommand) : Prop :=
  Ladder c.nextSeq (seqs r.2) r.1.ctx.nextSeq ∧
  (r.1.ctx.pending ++ r.1.ctx.done.map Prod.fst).Perm (c.pending ++ c.done.map Prod.fst ++ seqs r.2)

/-- Cancelling first, then advancing, keeps the books. -/
theorem AdvanceBooks.after_cancel {σ : Type} {c d : Ctx} {cmds : Array WorkflowCommand}
    {r : Run σ × Array WorkflowCommand} (hc : CancelBooks c d cmds) (h : AdvanceBooks d r) :
    AdvanceBooks c (r.1, cmds ++ r.2) := by
  obtain ⟨hn, hp, hs, _⟩ := hc
  refine ⟨?_, ?_⟩
  · simp only [seqs_append, hs, List.nil_append]; rw [← hn]; exact h.1
  · simp only [seqs_append, hs, List.nil_append]; exact h.2.trans (hp.append_right _)

/-- What one `advance` does to the bookkeeping: its start commands are
numbered on from the counter, each becomes pending, and cancelled timers move
from pending to resolved. -/
theorem advance_books {σ : Type} (env : Env) (now : Tick) (c : Ctx) (st : σ) (p : StWf σ Payload) :
    AdvanceBooks c (advance env now c st p) := by
  induction p generalizing c st with
  | pure v =>
    rw [advance.eq_1]
    have h : seqs #[completeCmd v] = [] := rfl
    exact ⟨by rw [h]; exact .nil _, by rw [h, List.append_nil]⟩
  | fail m =>
    rw [advance.eq_2]
    have h : seqs #[endCmd c m] = [] := by
      show [endCmd c m].filterMap seqOf = []
      unfold endCmd; split <;> rfl
    exact ⟨by rw [h]; exact .nil _, by rw [h, List.append_nil]⟩
  | start op k ih =>
    obtain ⟨hl, hp⟩ := ih ⟨c.nextSeq⟩ { c with nextSeq := c.nextSeq + 1, pending := c.pending ++ [c.nextSeq],
                                                 kinds := c.kinds ++ [(c.nextSeq, op.kind)],
                                                 locals := c.locals ++ localEntry c.nextSeq op } st
    rw [advance_start]
    dsimp only [AdvanceBooks]
    rw [seqs_opCmd]
    refine ⟨.cons hl, hp.trans (List.perm_iff_count.mpr fun a => ?_)⟩
    simp only [List.count_append, List.count_cons, List.count_nil]
    omega
  | await hs w k ih =>
    rw [advance_await]
    split
    · exact ih _ c st
    · split
      · dsimp only
        split
        · exact AdvanceBooks.after_cancel (deliverCancel_books c) (ih _ _ st)
        · obtain ⟨hn, hp, hs, _⟩ := deliverCancel_books c
          exact ⟨by rw [hs, hn]; exact .nil _, by simpa [hs] using hp⟩
      · exact ⟨.nil _, by simp [seqs]⟩
    · exact ⟨.nil _, by simp [seqs, seqOf, failCmd]⟩
  | time k ih => exact ih _ c st
  | rand k ih =>
    rw [advance_rand]
    obtain ⟨hl, hp⟩ := ih c.gen.next.1 { c with gen := c.gen.next.2 } st
    exact ⟨hl, hp⟩
  | getState k ih => exact ih st c st
  | setState st' k ih => exact ih c st'
  | waitUntil cond k ih =>
    rw [advance_waitUntil]
    split
    · exact ih _ c st
    · split
      · exact AdvanceBooks.after_cancel (deliverCancel_books c) (ih _ _ st)
      · exact ⟨.nil _, by simp [seqs]⟩
  | cancel h k ih =>
    rw [advance_cancel]
    exact AdvanceBooks.after_cancel (cancelOp_books c h.seq) (ih _ st)
  | cancelRequested k ih => exact ih _ c st
  | info k ih => exact ih _ c st
  | continueAsNew can =>
    rw [advance.eq_13]
    have h : seqs #[continueAsNewCmd c can] = [] := rfl
    exact ⟨by rw [h]; exact .nil _, by rw [h, List.append_nil]⟩
  | patch id dep k ih =>
    rw [advance_patch]
    split
    · exact ih _ c st
    · dsimp only
      split
      · obtain ⟨hl, hp⟩ := ih _ { c with patches := c.patches ++ [(id, _)] } st
        have h : ∀ r : Array WorkflowCommand, seqs (#[patchCmd id dep] ++ r) = seqs r := fun r => by
          rw [seqs_append]; rfl
        exact ⟨by rw [h]; exact hl, by rw [h]; exact hp⟩
      · obtain ⟨hl, hp⟩ := ih _ { c with patches := c.patches ++ [(id, _)] } st
        exact ⟨hl, hp⟩
  | upsert sa m k ih =>
    rw [advance_upsert]
    obtain ⟨hl, hp⟩ := ih { c with info := { c.info with
      searchAttributes := c.info.searchAttributes.merge sa, memo := Fields.merge c.info.memo m } } st
    dsimp only [AdvanceBooks]
    rw [seqs_append, upsertCmds_seqs, List.nil_append]
    exact ⟨hl, hp⟩

/-- The bookkeeping invariant of a run, for the list `l` of operations it has
started: they are numbered `1, 2, …` up to the counter, and each is either
pending or resolved, exactly once. -/
structure Inv (c : Ctx) (l : List UInt32) : Prop where
  ladder : Ladder 1 l c.nextSeq
  perm : (c.pending ++ c.done.map Prod.fst).Perm l

/-- A new run: nothing started yet. -/
theorem Inv.init (gen : Random.Gen) (info : WorkflowInfo) : Inv { nextSeq := 1, gen, info } [] :=
  ⟨.nil 1, by simp⟩

/-- `advance` keeps the invariant, adding the operations it starts. -/
theorem Inv.advance {c : Ctx} {l : List UInt32} (h : Inv c l) {σ : Type} (env : Env) (now : Tick)
    (st : σ) (p : StWf σ Payload) :
    Inv (advance env now c st p).1.ctx (l ++ seqs (advance env now c st p).2) := by
  obtain ⟨hl, hp⟩ := advance_books env now c st p
  exact ⟨h.ladder.append hl, hp.trans (h.perm.append_right _)⟩

/-- Recording an outcome keeps the invariant: the operation moves from
pending to resolved. -/
theorem Inv.record {s : RunState} {l : List UInt32} (h : Inv s.ctx l) {kind : String}
    {seq : UInt32} {r : Outcome} {st' : Option RunState}
    (hr : record kind seq r (some s) = .ok st') : ∃ s', st' = some s' ∧ Inv s'.ctx l := by
  simp only [Temporal.Machine.record] at hr
  split at hr
  · rename_i hc
    injection hr with hr
    subst hr
    refine ⟨_, rfl, h.ladder, ?_⟩
    have hm : seq ∈ s.ctx.pending := by simpa using hc
    refine List.Perm.trans ?_ h.perm
    simp only [RunState.mapCtx_ctx, List.map_append, List.map_cons, List.map_nil]
    have h₁ : List.Perm ((s.ctx.pending.erase seq ++ s.ctx.done.map Prod.fst) ++ [seq])
        (seq :: (s.ctx.pending.erase seq ++ s.ctx.done.map Prod.fst)) := List.perm_append_comm
    have h₂ : List.Perm ((seq :: s.ctx.pending.erase seq) ++ s.ctx.done.map Prod.fst)
        (s.ctx.pending ++ s.ctx.done.map Prod.fst) :=
      (List.perm_cons_erase hm).symm.append_right _
    rw [← List.append_assoc]
    exact h₁.trans h₂
  · cases hr

/-- Jobs that continue a cached run: anything but starting it and evicting it. -/
def Continues (j : WorkflowActivationJob) : Prop :=
  match j.variant with
  | some (.initialize_workflow _) => False
  | some (.remove_from_cache _) => False
  | _ => True

/-- A job that only updates the run's state issues nothing and keeps the
invariant, if the update keeps it. -/
theorem map_keeps {l : List UInt32} {f : Except String (Option RunState)}
    (hf : ∀ st₁, f = .ok st₁ → ∃ s', st₁ = some s' ∧ Inv s'.ctx l)
    {st' : Option RunState} {cmds : Array WorkflowCommand}
    (hh : f.map (·, (#[] : Array WorkflowCommand)) = .ok (st', cmds)) :
    seqs cmds = [] ∧ ∃ s', st' = some s' ∧ Inv s'.ctx l := by
  cases hr : f with
  | error e => rw [hr] at hh; cases hh
  | ok st₁ =>
    rw [hr] at hh
    cases hh
    exact ⟨rfl, hf _ hr⟩

/-- A change of the bookkeeping that keeps counter, pending and resolved
operations keeps the invariant. -/
theorem Inv.of_books {c c' : Ctx} {l : List UInt32} (h : Inv c l) (hn : c'.nextSeq = c.nextSeq)
    (hp : c'.pending = c.pending) (hd : c'.done = c.done) : Inv c' l :=
  ⟨hn ▸ h.ladder, by rw [hp, hd]; exact h.perm⟩

/-! ### Signals, queries and updates -/

/-- A signal changes the workflow's state (or is noted as dropped); it starts
and resolves nothing. -/
theorem applySignal_books (s : RunState) (sg : coresdk.workflow_activation.SignalWorkflow) :
    (applySignal s sg).ctx.nextSeq = s.ctx.nextSeq ∧ (applySignal s sg).ctx.pending = s.ctx.pending ∧
      (applySignal s sg).ctx.done = s.ctx.done := by
  unfold applySignal
  split
  · split <;> exact ⟨rfl, rfl, rfl⟩
  · exact ⟨rfl, rfl, rfl⟩

theorem seqOf_updateCmd (pid : String) (r : coresdk.workflow_commands.UpdateResponse.response_Type) :
    seqOf (updateCmd pid r) = none := rfl

theorem seqOf_answerQuery (st : Option RunState) (q : coresdk.workflow_activation.QueryWorkflow) :
    seqOf (answerQuery st q) = none := rfl

/-- An update leaves the bookkeeping as it is and issues only update
responses. -/
theorem applyUpdate_books (s : RunState) (u : coresdk.workflow_activation.DoUpdate) :
    (applyUpdate s u).1.ctx = s.ctx ∧ seqs (applyUpdate s u).2 = [] := by
  unfold applyUpdate
  split
  · exact ⟨rfl, rfl⟩
  · split
    · exact ⟨rfl, rfl⟩
    · split
      · exact ⟨rfl, rfl⟩
      · split
        · exact ⟨rfl, rfl⟩
        · exact ⟨rfl, rfl⟩

/-- **A rejected update changes nothing.** If the validator runs and rejects
the update, the run's state is as before; only the rejection is sent. -/
theorem applyUpdate_rejected (s : RunState) (u : coresdk.workflow_activation.DoUpdate)
    (h : UpdateHandler s.σ) (hl : s.handlers.updates.lookup u.name = some h)
    (hv : u.run_validator = true) (e : String) (he : h.validate s.run.state u.input = .error e) :
    (applyUpdate s u).1 = s := by
  unfold applyUpdate
  split
  · rfl
  · simp only [hl, hv, he, ite_true]

/-- **A child workflow resolves in two steps.** When its start succeeds, it
stays pending and no outcome changes: only its run id is noted. -/
theorem resolveChildStart_succeeded (r : coresdk.workflow_activation.ResolveChildWorkflowExecutionStart)
    (ok : coresdk.workflow_activation.ResolveChildWorkflowExecutionStartSuccess)
    (hok : r.status = some (.succeeded ok)) {s : RunState} {st' : Option RunState}
    (h : resolveChildStart r (some s) = .ok st') :
    ∃ s', st' = some s' ∧ s'.ctx.pending = s.ctx.pending ∧ s'.ctx.done = s.ctx.done ∧
      s'.ctx.nextSeq = s.ctx.nextSeq := by
  simp only [resolveChildStart, hok] at h
  split at h
  · injection h with h; subst h; exact ⟨_, rfl, rfl, rfl, rfl⟩
  · cases h

/-- Resolving a child workflow's start keeps the invariant: it stays pending,
or (if it could not start) moves to resolved. -/
theorem Inv.resolveChildStart {s : RunState} {l : List UInt32} (h : Inv s.ctx l)
    (r : coresdk.workflow_activation.ResolveChildWorkflowExecutionStart) {st' : Option RunState}
    (hr : Temporal.Machine.resolveChildStart r (some s) = .ok st') :
    ∃ s', st' = some s' ∧ Inv s'.ctx l := by
  cases hs : r.status with
  | none => simp only [Temporal.Machine.resolveChildStart, hs] at hr; cases hr
  | some v =>
    cases v with
    | succeeded ok =>
      obtain ⟨s', rfl, hp, hd, hn⟩ := resolveChildStart_succeeded r ok hs hr
      exact ⟨s', rfl, hn ▸ h.ladder, by rw [hp, hd]; exact h.perm⟩
    | failed f =>
      simp only [Temporal.Machine.resolveChildStart, hs] at hr; exact h.record hr
    | cancelled c =>
      simp only [Temporal.Machine.resolveChildStart, hs] at hr; exact h.record hr

/-! ### Local activities -/

theorem Except.bind_eq_ok.{u, v} {ε : Type u} {α β : Type v} {x : Except ε α} {f : α → Except ε β} {y : β}
    (h : x.bind f = .ok y) : ∃ a, x = .ok a ∧ f a = .ok y := by
  cases x with
  | error e => cases h
  | ok a => exact ⟨a, rfl, h⟩

/-- A fired timer keeps the invariant (a local activity's backoff timer only
makes the next attempt due). -/
theorem Inv.fireTimer {s : RunState} {l : List UInt32} (h : Inv s.ctx l) {seq : UInt32}
    {st' : Option RunState} (hr : fireTimer seq (some s) = .ok st') : ∃ s', st' = some s' ∧ Inv s'.ctx l := by
  unfold Temporal.Machine.fireTimer at hr
  cases hrec : Temporal.Machine.record "timer" seq (.ok Payload.null) (some s) with
  | error e => rw [hrec] at hr; cases hr
  | ok st₁ =>
    rw [hrec] at hr
    obtain ⟨s₁, rfl, h₁⟩ := h.record hrec
    cases hr
    exact ⟨_, rfl, h₁.of_books rfl rfl rfl⟩

/-- A local activity attempt's own resolution keeps the invariant: a later
attempt moves from pending to resolved, the first stays pending for the call. -/
theorem Inv.resolveAttempt {s : RunState} {l : List UInt32} (h : Inv s.ctx l) {cmd orig : UInt32}
    {res : Option coresdk.activity_result.ActivityResolution} {st₁ : Option RunState}
    (hr : resolveAttempt cmd orig res s = .ok st₁) : ∃ s₁, st₁ = some s₁ ∧ Inv s₁.ctx l := by
  unfold Temporal.Machine.resolveAttempt at hr
  split at hr
  · cases hr; exact ⟨s, rfl, h⟩
  · exact h.record hr

/-- What a resolution does to the call keeps the invariant: a backoff only
changes the call's phase, an outcome moves the call to resolved. -/
theorem Inv.finishLocal {s : RunState} {l : List UInt32} (h : Inv s.ctx l) {orig : UInt32}
    {cancelling : Bool} {res : Option coresdk.activity_result.ActivityResolution}
    {st' : Option RunState} (hr : finishLocal orig cancelling res (some s) = .ok st') :
    ∃ s', st' = some s' ∧ Inv s'.ctx l := by
  unfold Temporal.Machine.finishLocal at hr
  split at hr
  · split at hr
    · exact h.record hr
    · cases hr; exact ⟨_, rfl, h.of_books rfl rfl rfl⟩
  · exact h.record hr

/-- **A backoff becomes a timer**: a call whose backoff is due starts a
timer of the backoff's length with the next number, and waits on it. -/
theorem retryOne_backoff (c : Ctx) (orig : UInt32) (l : LocalCall) (b : Backoff)
    (hp : orig ∈ c.pending) (hl : c.locals.lookup orig = some l) (hb : l.phase = .backoffDue b) :
    retryOne c orig =
      (({ c with nextSeq := c.nextSeq + 1, pending := c.pending ++ [c.nextSeq] } : Ctx).setPhase orig
          (.sleeping c.nextSeq b),
       #[timerCmd c.nextSeq b.ms]) := by
  unfold retryOne
  rw [if_pos (by simpa using hp), hl]
  simp only [hb]

/-- **After the timer, the next attempt**: a call whose backoff timer has
fired is scheduled again with the next number, the attempt number, first
schedule time and origin that Core gave with the backoff, and the call's
activity id. -/
theorem retryOne_retry (c : Ctx) (orig : UInt32) (l : LocalCall) (b : Backoff)
    (hp : orig ∈ c.pending) (hl : c.locals.lookup orig = some l) (hb : l.phase = .retryDue b) :
    retryOne c orig =
      (({ c with nextSeq := c.nextSeq + 1, pending := c.pending ++ [c.nextSeq] } : Ctx).setPhase orig
          (.running c.nextSeq),
       #[localActivityCmd c.nextSeq orig l.type l.args l.opts (some b)]) := by
  unfold retryOne
  rw [if_pos (by simpa using hp), hl]
  simp only [hb]

/-- **A local activity cancelled between attempts ends at once**, as
cancelled, and its backoff timer is cancelled: no attempt follows. -/
theorem cancelOp_local_sleeping (c : Ctx) (seq t : UInt32) (l : LocalCall) (b : Backoff)
    (hp : seq ∈ c.pending) (hc : seq ∉ c.cancelling) (hk : c.kinds.lookup seq = some .localActivity)
    (hl : c.locals.lookup seq = some l) (hph : l.phase = .sleeping t b) :
    cancelOp c seq =
      ((c.resolve t (.error (.canceled "Timer canceled"))).resolve seq localCancelled, #[cancelTimerCmd t]) := by
  unfold cancelOp
  rw [if_pos (by simp [hp, hc]), hk]
  simp only [hl, Option.map, hph]

/-- **A local activity resolution keeps the invariant**, backoffs included. -/
theorem Inv.resolveActivity {s : RunState} {l : List UInt32} (h : Inv s.ctx l)
    {r : coresdk.workflow_activation.ResolveActivity} {st' : Option RunState}
    (hr : resolveActivity r (some s) = .ok st') : ∃ s', st' = some s' ∧ Inv s'.ctx l := by
  unfold Temporal.Machine.resolveActivity at hr
  split at hr
  · simp only [Temporal.Machine.resolveLocal] at hr
    split at hr
    · cases hr
    · obtain ⟨st₁, ha, hf⟩ := Except.bind_eq_ok hr
      obtain ⟨s₁, rfl, h₁⟩ := h.resolveAttempt ha
      exact h₁.finishLocal hf
  · exact h.record hr

/-- A job that continues a run issues nothing, keeps the run cached, and
keeps the invariant. -/
theorem handleJob_continues (env : Env) (now : Tick) {s : RunState} {l : List UInt32}
    (h : Inv s.ctx l) (j : WorkflowActivationJob) (hj : Continues j)
    {st' : Option RunState} {cmds : Array WorkflowCommand}
    (hh : handleJob env now (some s) j = .ok (st', cmds)) :
    seqs cmds = [] ∧ ∃ s', st' = some s' ∧ Inv s'.ctx l := by
  obtain ⟨v⟩ := j
  rcases v with _ | v
  · simp only [handleJob] at hh
    cases hh
    exact ⟨rfl, _, rfl, h⟩
  cases v
  all_goals first
    | exact (show False from hj).elim
    | (simp only [handleJob] at hh; exact map_keeps (fun _ hr => h.record hr) hh)
    | (simp only [handleJob] at hh; exact map_keeps (fun _ hr => h.resolveChildStart _ hr) hh)
    | (simp only [handleJob] at hh; exact map_keeps (fun _ hr => h.fireTimer hr) hh)
    | (simp only [handleJob] at hh; exact map_keeps (fun _ hr => h.resolveActivity hr) hh)
    | (simp only [handleJob, Option.map] at hh; cases hh; exact ⟨rfl, _, rfl, h.ladder, h.perm⟩)
    | (simp only [handleJob] at hh; cases hh
       obtain ⟨hn, hp, hd⟩ := applySignal_books s _
       exact ⟨rfl, _, rfl, h.of_books hn hp hd⟩)
    | (simp only [handleJob] at hh; cases hh
       obtain ⟨hc, hq⟩ := applyUpdate_books s _
       exact ⟨hq, _, rfl, hc ▸ h⟩)

/-- Once a job fails, the rest of the activation keeps the error. -/
theorem foldl_stepJob_error (env : Env) (now : Tick) (e : String)
    (jobs : List WorkflowActivationJob) : jobs.foldl (stepJob env now) (.error e) = .error e := by
  induction jobs with
  | nil => rfl
  | cons _ _ ih => exact ih

/-- Jobs that continue a run issue nothing and keep the invariant. -/
theorem foldl_continues (env : Env) (now : Tick) (jobs : List WorkflowActivationJob)
    (hj : ∀ j ∈ jobs, Continues j) (l : List UInt32) (s : RunState) (cmds : Array WorkflowCommand)
    (h : Inv s.ctx l) {st' : Option RunState} {cmds' : Array WorkflowCommand}
    (hf : jobs.foldl (stepJob env now) (.ok (some s, cmds)) = .ok (st', cmds')) :
    seqs cmds' = seqs cmds ∧ ∃ s', st' = some s' ∧ Inv s'.ctx l := by
  induction jobs generalizing s cmds with
  | nil =>
    simp only [List.foldl_nil, Except.ok.injEq, Prod.mk.injEq] at hf
    obtain ⟨rfl, rfl⟩ := hf
    exact ⟨rfl, s, rfl, h⟩
  | cons j js ih =>
    rw [List.foldl_cons] at hf
    match hs : handleJob env now (some s) j with
    | .ok (st₁, more) =>
      obtain ⟨hm, s₁, rfl, h₁⟩ := handleJob_continues env now h j (hj j (by simp)) hs
      simp only [stepJob, hs] at hf
      obtain ⟨hc, hr⟩ := ih (fun j hm => hj j (by simp [hm])) s₁ _ h₁ hf
      exact ⟨by rw [hc, seqs_append, hm, List.append_nil], hr⟩
    | .error e =>
      simp only [stepJob, hs, foldl_stepJob_error] at hf
      cases hf

/-- Resuming keeps the invariant, adding the operations started. -/
theorem resume_inv (env : Env) (now : Tick) {s : RunState} {l : List UInt32} (h : Inv s.ctx l) :
    ∃ s', (resume env now (some s)).1 = some s' ∧
      Inv s'.ctx (l ++ seqs (resume env now (some s)).2) := by
  obtain ⟨σ, hd, st, blocked, c⟩ := s
  cases blocked with
  | waiting hs w k => exact ⟨_, rfl, h.advance env now _ _⟩
  | condition cond k => exact ⟨_, rfl, h.advance env now _ _⟩
  | finished => exact ⟨_, rfl, by simpa [resume, seqs] using h⟩

/-- Query answers carry no sequence numbers. -/
theorem seqs_queries (st : Option RunState) (qs : List coresdk.workflow_activation.QueryWorkflow) :
    seqs (qs.map (answerQuery st)).toArray = [] := by
  simp [seqs, List.filterMap_eq_nil_iff, seqOf_answerQuery]

/-- What the retry step does to the bookkeeping, as `advance` does: its
commands start operations numbered on from the counter, and each becomes
pending. -/
def RetryBooks (c c' : Ctx) (cmds : Array WorkflowCommand) : Prop :=
  Ladder c.nextSeq (seqs cmds) c'.nextSeq ∧
  (c'.pending ++ c'.done.map Prod.fst).Perm (c.pending ++ c.done.map Prod.fst ++ seqs cmds)

theorem RetryBooks.refl (c : Ctx) : RetryBooks c c #[] := ⟨.nil _, by simp [seqs]⟩

theorem RetryBooks.trans {c₁ c₂ c₃ : Ctx} {a b : Array WorkflowCommand}
    (h₁ : RetryBooks c₁ c₂ a) (h₂ : RetryBooks c₂ c₃ b) : RetryBooks c₁ c₃ (a ++ b) := by
  refine ⟨by rw [seqs_append]; exact h₁.1.append h₂.1, ?_⟩
  rw [seqs_append, ← List.append_assoc]
  exact h₂.2.trans (h₁.2.append_right _)

/-- Starting one operation with the next number, whatever else changes
besides counter, pending and resolved operations. -/
theorem RetryBooks.start (c : Ctx) (f : Ctx → Ctx)
    (hf : ∀ d, (f d).nextSeq = d.nextSeq ∧ (f d).pending = d.pending ∧ (f d).done = d.done)
    (cmd : WorkflowCommand) (hcmd : seqOf cmd = some c.nextSeq) :
    RetryBooks c (f { c with nextSeq := c.nextSeq + 1, pending := c.pending ++ [c.nextSeq] }) #[cmd] := by
  obtain ⟨hn, hp, hd⟩ := hf { c with nextSeq := c.nextSeq + 1, pending := c.pending ++ [c.nextSeq] }
  have hs : seqs #[cmd] = [c.nextSeq] := by simp [seqs, hcmd]
  refine ⟨by rw [hs, hn]; exact .cons (.nil _), ?_⟩
  rw [hp, hd, hs]
  exact List.perm_iff_count.mpr fun a => by simp only [List.count_append]; omega

theorem retryOne_books (c : Ctx) (orig : UInt32) :
    RetryBooks c (retryOne c orig).1 (retryOne c orig).2 := by
  unfold retryOne
  split
  · split
    · split
      · exact RetryBooks.start c (·.setPhase orig _) (fun _ => ⟨rfl, rfl, rfl⟩) _ rfl
      · exact RetryBooks.start c (·.setPhase orig _) (fun _ => ⟨rfl, rfl, rfl⟩) _ rfl
      · exact RetryBooks.refl c
    · exact RetryBooks.refl c
  · exact RetryBooks.refl c

theorem retryAll_books (c : Ctx) (l : List UInt32) :
    RetryBooks c (retryAll c l).1 (retryAll c l).2 := by
  induction l generalizing c with
  | nil => exact RetryBooks.refl c
  | cons orig rest ih => exact (retryOne_books c orig).trans (ih _)

/-- The retry step keeps the invariant, adding the operations it starts
(backoff timers and next attempts). -/
theorem Inv.retryLocals {s : RunState} {l : List UInt32} (h : Inv s.ctx l) :
    ∃ s', (retryLocals (some s)).1 = some s' ∧ Inv s'.ctx (l ++ seqs (retryLocals (some s)).2) := by
  obtain ⟨hl, hp⟩ := retryAll_books s.ctx (s.ctx.locals.map (·.1))
  exact ⟨_, rfl, h.ladder.append hl, hp.trans (h.perm.append_right _)⟩

/-- **An activation that continues a run keeps the invariant**: the run stays
cached, and the operations it starts are added, numbered on from the run's
counter. -/
theorem activate_inv (env : Env) (s : RunState) (l : List UInt32) (h : Inv s.ctx l)
    (act : WorkflowActivation) (hj : ∀ j ∈ act.jobs.toList, Continues j)
    {cmds : Array WorkflowCommand}
    (hs : (activate env (some s) act).2.status = some (.successful { commands := cmds })) :
    ∃ s', (activate env (some s) act).1 = some s' ∧ Inv s'.ctx (l ++ seqs cmds) := by
  dsimp only [activate] at hs ⊢
  split at hs
  · rename_i st₁ cmds₁ hf
    obtain ⟨hc, s₁, rfl, h₁⟩ := foldl_continues env _ _
      (fun j hm => hj j (List.mem_filter.mp hm).1) l s #[] h hf
    simp only [Option.some.injEq, WorkflowActivationCompletion.status_Type.successful.injEq] at hs
    simp only
    obtain ⟨s₂, hq, h₂⟩ := h₁.retryLocals
    obtain ⟨s', h', hi⟩ := resume_inv env (tick act) h₂
    refine ⟨s', by rw [hq]; exact h', ?_⟩
    cases hs
    rw [hq]
    rw [seqs_append, seqs_append, seqs_append, hc, seqs_queries]
    simpa [seqs, List.append_assoc] using hi
  · simp at hs

/-- **A run's first activation** (start job, then jobs that continue it)
establishes the invariant: it has started exactly the operations of its
commands, numbered from 1. -/
theorem activate_first_inv (env : Env) (act : WorkflowActivation)
    (init : coresdk.workflow_activation.InitializeWorkflow) (rest : List WorkflowActivationJob)
    (hjobs : act.jobs.toList = { variant := some (.initialize_workflow init) } :: rest)
    (hj : ∀ j ∈ rest, Continues j) {cmds : Array WorkflowCommand}
    (hs : (activate env none act).2.status = some (.successful { commands := cmds })) :
    ∃ s', (activate env none act).1 = some s' ∧ Inv s'.ctx (seqs cmds) := by
  dsimp only [activate] at hs ⊢
  have hfilter : act.jobs.toList.filter (!isQuery ·) =
      { variant := some (.initialize_workflow init) } :: rest.filter (!isQuery ·) := by
    rw [hjobs, List.filter_cons]; rfl
  rw [hfilter, List.foldl_cons] at hs ⊢
  split at hs
  · rename_i st₁ cmds₁ hf
    simp only [stepJob, handleJob] at hf
    cases hw : env.workflows.find? (fun wf => wf.name == init.workflow_type) with
    | some wf =>
      simp only [hw, Array.empty_append] at hf
      obtain ⟨hc, s₁, rfl, h₁⟩ := foldl_continues env _ _
        (fun j hm => hj j (List.mem_filter.mp hm).1) [] _ _ (Inv.init _ _) hf
      simp only [Option.some.injEq, WorkflowActivationCompletion.status_Type.successful.injEq] at hs
      simp only
      obtain ⟨s₂, hq, h₂⟩ := h₁.retryLocals
      obtain ⟨s', h', hi⟩ := resume_inv env (tick act) h₂
      refine ⟨s', by rw [hq]; exact h', ?_⟩
      cases hs
      rw [hq]
      rw [seqs_append, seqs_append, seqs_append, hc, seqs_queries]
      simpa [seqs, List.append_assoc] using hi
    | none =>
      simp only [hw, foldl_stepJob_error] at hf
      cases hf
  · simp at hs

/-- An activation's own timer and activity commands are numbered on from the
run's counter: `n, n+1, …`. -/
theorem activate_ladder (env : Env) (s : RunState) (l : List UInt32) (h : Inv s.ctx l)
    (act : WorkflowActivation) (hj : ∀ j ∈ act.jobs.toList, Continues j)
    {cmds : Array WorkflowCommand}
    (hs : (activate env (some s) act).2.status = some (.successful { commands := cmds })) :
    ∃ s', (activate env (some s) act).1 = some s' ∧
      Ladder s.ctx.nextSeq (seqs cmds) s'.ctx.nextSeq := by
  obtain ⟨s', h', hi⟩ := activate_inv env s l h act hj hs
  exact ⟨s', h', h.ladder.of_append hi.ladder⟩

/-! ## Patches -/

/-- A patch already decided in this run keeps its answer and writes nothing. -/
theorem advance_patch_memo {σ : Type} (env : Env) (now : Tick) (c : Ctx) (st : σ) (id : String)
    (dep : Bool) (b : Bool) (hb : c.patches.lookup id = some b) (k : Bool → StWf σ Payload) :
    advance env now c st (.patch id dep k) = advance env now c st (k b) := by
  rw [advance_patch, hb]

/-- In an activation that does not replay, a first patch check takes the new
path and writes the marker in front of what follows. -/
theorem advance_patch_new {σ : Type} (env : Env) (now : Tick) (c : Ctx) (st : σ) (id : String)
    (dep : Bool) (hn : c.patches.lookup id = none) (hr : now.replaying = false)
    (k : Bool → StWf σ Payload) :
    advance env now c st (.patch id dep k) =
      let r := advance env now { c with patches := c.patches ++ [(id, true)] } st (k true)
      (r.1, #[patchCmd id dep] ++ r.2) := by
  rw [advance_patch, hn]; simp [hr]

/-- When replaying, a first patch check takes the new path exactly when the
history holds its marker, and writes the marker only then. -/
theorem advance_patch_replay {σ : Type} (env : Env) (now : Tick) (c : Ctx) (st : σ) (id : String)
    (dep : Bool) (hn : c.patches.lookup id = none) (hr : now.replaying = true)
    (k : Bool → StWf σ Payload) :
    advance env now c st (.patch id dep k) =
      let b := c.notifiedPatches.contains id
      let r := advance env now { c with patches := c.patches ++ [(id, b)] } st (k b)
      if b then (r.1, #[patchCmd id dep] ++ r.2) else r := by
  rw [advance_patch, hn]; simp [hr]

/-! ## Replay after eviction -/

/-- Two activations that agree in everything `activate` reads: run id, jobs
and the `Tick` (time, history length and size, continue-as-new suggestion
come from history; the replay flag only matters to `Wf.patched`, see the
module doc). -/
def Agree (a b : WorkflowActivation) : Prop :=
  a.run_id = b.run_id ∧ tick a = tick b ∧ a.jobs = b.jobs

/-- `activate` reads only run id, `Tick` and jobs. -/
theorem activate_congr (env : Env) (st : Option RunState) {a b : WorkflowActivation}
    (h : Agree a b) : activate env st a = activate env st b := by
  obtain ⟨h₁, h₂, h₃⟩ := h
  unfold activate
  rw [h₁, h₂, h₃]

/-- Two lists of activations that agree pairwise. -/
inductive AllAgree : List WorkflowActivation → List WorkflowActivation → Prop
  | nil : AllAgree [] []
  | cons {a b : WorkflowActivation} {as bs : List WorkflowActivation} :
      Agree a b → AllAgree as bs → AllAgree (a :: as) (b :: bs)

/-- The worker loop for one run: process activations in order, threading the
cached state, and collect the completions sent to Core. -/
def runActivations (env : Env) : Option RunState → List WorkflowActivation →
    List WorkflowActivationCompletion
  | _, [] => []
  | st, a :: as => (activate env st a).2 :: runActivations env (activate env st a).1 as

/-- An eviction (an activation whose only job is `remove_from_cache`, as Core
sends it) drops the run's state, whatever it was, and answers with no
commands. -/
theorem activate_evict (env : Env) (st : Option RunState) (ev : WorkflowActivation)
    (r : coresdk.workflow_activation.RemoveFromCache)
    (hev : ev.jobs.toList = [{ variant := some (.remove_from_cache r) }]) :
    (activate env st ev).1 = none ∧
    (activate env st ev).2.status = some (.successful { commands := #[] }) := by
  dsimp only [activate]
  rw [hev]
  exact ⟨rfl, rfl⟩

/-- **Replay after eviction reproduces the run.** After an eviction, whatever
state the run had, replaying its activations from history (`replayed`, which
agree with the original activations `acts`) yields exactly the completions,
and so the commands, of the original run that started from no state. -/
theorem replay_after_eviction (env : Env) (st : Option RunState) (ev : WorkflowActivation)
    (r : coresdk.workflow_activation.RemoveFromCache)
    (hev : ev.jobs.toList = [{ variant := some (.remove_from_cache r) }])
    (acts replayed : List WorkflowActivation) (hagree : AllAgree replayed acts) :
    runActivations env (activate env st ev).1 replayed = runActivations env none acts := by
  rw [(activate_evict env st ev r hev).1]
  generalize (none : Option RunState) = s
  induction hagree generalizing s with
  | nil => rfl
  | cons hab _ ih =>
    simp only [runActivations, activate_congr env s hab, ih]

end Temporal.Machine
