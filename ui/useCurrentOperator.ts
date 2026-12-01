import { computed, type ComputedRef } from 'vue'

/**
 * Placeholder in circuit templates that the UI replaces with the logged-in user's operator id,
 * e.g. `operatorId: "$OPERATOR_ID"` on operator-join-conference / operator-detach-conference.
 */
export const OPERATOR_ID_PLACEHOLDER = '$OPERATOR_ID'

/** The operator the current user acts as. */
export interface CurrentOperator {
  /** Value sent as operatorId. */
  id: string
  /** Shown in the form, e.g. the user's display name. */
  label: string
}

/**
 * The logged-in user as an operator.
 *
 * TODO: wire to the real source of the current user's operator id: the auth / user store,
 * or the user's address-book entry. Confirm with the backend which id `operatorId`
 * expects (user id, address-book id or extension number).
 *
 * @returns `currentOperator`, or `null` while unknown (Run is then disabled)
 */
export function useCurrentOperator(): { currentOperator: ComputedRef<CurrentOperator | null> } {
  // e.g. const userStore = useUserStore()
  const currentOperator = computed<CurrentOperator | null>(() => {
    // const user = userStore.currentUser
    // return user ? { id: user.operatorId, label: user.displayName } : null
    return null
  })

  return { currentOperator }
}
