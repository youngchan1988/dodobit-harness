// The two events this package owns: the `system-prompt/assemble` waterfall and
// the `system-prompt/change` notification.
//
// Source: `index.ts:18-38` (the `Events` declaration) and the dispatch sites
// `index.ts:625-628` (`this.ctx.waterfall(...)`) and `index.ts:418`
// (`this.ctx.emit('system-prompt/change')`).
//
// # Deviations from the TS source, all deliberate
//
// **The assemble waterfall is typed here, not on the cordis event bus.** The
// delivered cordis kernel carries `EventValue` as a closed enum
// (`Null | Bool | Int | Str`, `cordis/events.mbt:39-44`) because a MoonBit
// event bus is one payload type per bus and a listener return is a value, not a
// callback that can carry a `PromptAssembly`. `system-prompt/assemble` needs
// exactly that: its listeners receive the assembly and return a replacement
// that is authoritative. Rather than widen the accepted kernel, this package
// hosts the waterfall it owns — a listener table plus a chain runner — and
// keeps the delivered `cordis` untouched. What it must NOT re-derive is the
// routing contract, so dispatch still consults the scope package:
// `ScopeCarrier::admits` decides which listeners see the dispatch, and
// `check_scoped_dispatch` is the same declared-event check the scope invariant
// performs (`scope/invariant.mbt:91`), run here as the dispatch's precondition.
//
// **`system-prompt/change` is a small dedicated fan-out, not the ported
// `EventBus`.** Its payload is nothing, so a bus would carry nothing either
// way; what it must carry is a listener's FAILURE, because a TS listener that
// throws out of `emit` is what rolls a registration back
// (`system-prompt.spec.ts:268-287`). `EventValue` has no arm for a message, and
// an `emit`-mode dispatch discards return values anyway, so the notification
// gets its own two-method type. The event name and its deliberately unfiltered
// delivery are what stay from the TS declaration.
//
// **Sync-first.** `next` is a plain thunk returning the downstream presentation
// where TS returns `Promise<PromptPresentation>`; the ported waterfall in
// `cordis/events.mbt:328` makes the same substitution.
//
// **The payload is `PromptPresentation`, not `PromptAssembly`.** TS narrowed the
// waterfall's type so listeners transform text only; tool declarations stay
// provider-owned and are attached after the waterfall (`index.ts:673`, `:686`).
// `PromptPresentation` has no `tools` field, so the narrowing is structural.

///|
/// The `system-prompt/assemble` event name.
/// Source: `index.ts:31`.
/// Presentation waterfall over assembled sections, contexts, and variables.
/// Scoped listeners receive only that scope's presentations. The returned text
/// is authoritative; tool declarations remain provider-owned. A registered
/// complete section is restored after this waterfall, so listeners cannot add
/// to or replace that scope's system prompt.
pub let assemble_event : String = "system-prompt/assemble"

///|
/// The `system-prompt/change` event name.
/// Source: `index.ts:37`.
pub let change_event : String = "system-prompt/change"

///|
/// Describe a rejected scoped dispatch.
/// Source: `packages/core/scope/src/invariant.ts:18-31` — the two `fail(...)`
/// texts, each naming the event it rejected.
fn scoped_dispatch_message(error : @scope.ScopedDispatchError) -> String {
  match error {
    MissingCarrier(event) =>
      "\"" +
      event +
      "\" is a scope-filtered event but was dispatched without a scope carrier — " +
      "pass scopeTarget(base, subject) as the dispatch thisArg"
    SubjectMismatch(event) =>
      "\"" +
      event +
      "\" was dispatched with a scope carrier keyed to a DIFFERENT subject than its arguments name — " +
      "the carrier key and the event's subject must be the same object"
  }
}

///|
/// One registered `system-prompt/assemble` listener.
/// Source: `index.ts:31` — the listener signature, plus the routing state the
/// TS hook record keeps (`events.ts:120-123`): an owner to filter on and
/// whether it opted out of filtering.
priv struct AssemblyHook[V] {
  id : Int
  owner : @cordis.Context[V]
  global : Bool
  callback : (PromptPresentation, AssembleContext, () -> PromptPresentation) -> PromptPresentation
}

///|
/// The `system-prompt/assemble` waterfall: listeners composed around a final
/// continuation, in registration order.
/// Source: `index.ts:625-628` `this.ctx.waterfall(scopeTarget(this, scope),
/// 'system-prompt/assemble', assembly, context, () => Promise.resolve(assembly))`.
pub struct AssemblyWaterfall[V] {
  priv hooks : Array[AssemblyHook[V]]
  priv mut next_id : Int
}

///|
/// Create an empty waterfall.
pub fn[V] AssemblyWaterfall::new() -> AssemblyWaterfall[V] {
  { hooks: [], next_id: 0, }
}

///|
/// Register a listener.
/// Source: `events.ts:288-302` `on` with the `{ prepend, global }` options the
/// spec passes (`system-prompt.spec.ts:391`). The disposer names its own
/// registration and reports whether it was still live.
pub fn[V] AssemblyWaterfall::on(
  self : AssemblyWaterfall[V],
  listener : (PromptPresentation, AssembleContext, () -> PromptPresentation) -> PromptPresentation,
  owner : @cordis.Context[V],
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  let id = self.next_id
  self.next_id = id + 1
  let hook : AssemblyHook[V] = { id, owner, global, callback: listener, }
  if prepend {
    self.hooks.insert(0, hook)
  } else {
    self.hooks.push(hook)
  }
  fn() -> Bool {
    let mut found = -1
    for index, hook in self.hooks {
      if found < 0 && hook.id == id {
        found = index
      }
    }
    if found < 0 {
      false
    } else {
      let _ = self.hooks.remove(found)
      true
    }
  }
}

///|
/// Whether a listener owned by `ctx` may observe a dispatch through `carrier`.
/// Source: `events.ts:165-175` — `global` hooks bypass the filter, and the
/// filter is the carrier's own admission predicate
/// (`scope/scope.mbt:304` `ScopeCarrier::admits`).
///
/// `ctx` is taken by value and handed back, because the port's `Context` carries
/// no identity to test a borrowed copy against; the caller owns the value it
/// registered with.
fn[V] admits(
  carrier : @scope.ScopeCarrier[V],
  hook_owner : @cordis.Context[V],
  hook_global : Bool,
) -> Bool {
  if hook_global {
    true
  } else {
    carrier.admits(hook_owner)
  }
}

///|
/// Dispatch the assembly through a scope carrier.
/// Source: `index.ts:625-628`. The carrier decides both the routing (which
/// listeners run) and, through `check_scoped_dispatch`, that the dispatch is
/// declared: `system-prompt/assemble` names its routing subject, so a carrier
/// keyed to a different scope than the context names is a dispatch bug rather
/// than a silent miss.
///
/// The chain hands every listener the same `next`, which advances to the next
/// registration and falls back to the caller's own continuation once they are
/// exhausted — a listener that returns without calling it short-circuits the
/// rest, and the outermost return is the result.
pub fn[V] AssemblyWaterfall::dispatch(
  self : AssemblyWaterfall[V],
  carrier : @scope.ScopeCarrier[V],
  assembly : PromptPresentation,
  context : AssembleContext,
) -> Result[PromptPresentation, String] {
  match
    @scope.check_scoped_dispatch(
      assemble_event,
      @scope.DispatchReceiver::of(Some(carrier)),
      context.scope,
    ) {
    Err(error) => return Err(scoped_dispatch_message(error))
    Ok(_) => ()
  }
  let hooks : Array[AssemblyHook[V]] = []
  for hook in self.hooks {
    if admits(carrier, hook.owner, hook.global) {
      hooks.push(hook)
    }
  }
  let mut index = 0
  // `cell` holds `chain` so the closure can pass itself as the listeners' next.
  let cell : Array[() -> PromptPresentation] = []
  let chain = fn() -> PromptPresentation {
    let current = index
    index = current + 1
    match hooks.get(current) {
      Some(hook) => (hook.callback)(assembly, context, cell[0])
      None => assembly
    }
  }
  cell.push(chain)
  Ok(chain())
}

///|
/// One registered `system-prompt/change` listener.
/// Source: `index.ts:37` — the notification's `void` signature, extended so a
/// listener can reject the change the way a throwing TS listener does
/// (`system-prompt.spec.ts:276-279`).
priv struct ChangeHook {
  id : Int
  callback : () -> Result[Unit, String]
}

///|
/// The `system-prompt/change` fan-out.
/// Source: `index.ts:37` and `:418` — emitted when any prompt provider changes.
/// The notification is deliberately unfiltered, because a global change affects
/// every scope.
pub struct ChangeBus {
  priv hooks : Array[ChangeHook]
  priv mut next_id : Int
}

///|
/// Create an empty notification fan-out.
pub fn ChangeBus::new() -> ChangeBus {
  { hooks: [], next_id: 0, }
}

///|
/// Register a listener that may reject a change.
/// Source: `events.ts:288-302` — registration order is delivery order, and the
/// disposer names its own registration.
pub fn ChangeBus::on(
  self : ChangeBus,
  listener : () -> Result[Unit, String],
) -> () -> Unit {
  let id = self.next_id
  self.next_id = id + 1
  self.hooks.push({ id, callback: listener, })
  fn() {
    let mut found = -1
    for index, hook in self.hooks {
      if found < 0 && hook.id == id {
        found = index
      }
    }
    if found >= 0 {
      let _ = self.hooks.remove(found)
    }
  }
}

///|
/// Deliver one change to every listener in registration order, stopping at the
/// first rejection.
/// Source: `index.ts:418` — the notification `ScopedLayers` runs after a
/// registration or disposal. TS throws out of `emit`, which is what unwinds the
/// registration; the port reports the same first failure.
pub fn ChangeBus::emit(self : ChangeBus) -> Result[Unit, String] {
  for hook in self.hooks {
    match (hook.callback)() {
      Err(message) => return Err(message)
      Ok(_) => ()
    }
  }
  Ok(())
}
