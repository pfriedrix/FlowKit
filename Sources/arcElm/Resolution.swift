/// The state a reducer produced and the effect it returned.
struct Resolution<R: Reducer> {
    let state: R.State
    let effect: EffectOf<R>
}
