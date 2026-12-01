<!--
  Fragment Operations: circuit operations on dynamic fragments (dynamicFragment: true),
  grouped per fragment.

    create  (fragment buildSteps)    → createFragment(circuitId, fragmentTemplateId, request)
    delete  (fragment teardownSteps) → deleteFragment(circuitId, fragmentInstanceId, request)
    operate (neither)                → not wired yet (TODO)

  Each group shows how many instances the circuit has (no min/max limits enforced).
  Remove is disabled only when there are no instances.
  Delete and operate ask which instance first.

  Operator: parameters set to "$OPERATOR_ID" in the template (e.g. operatorId on
  operator-join-conference / operator-detach-conference) are filled by the UI with the
  current user's operator id. There is no picker; the user just sees who it runs as.
-->
<template>
  <div id="dynamic-fragment-operations">
    <div v-for="group in groups" :key="group.fragmentId" class="mb-4">
      <!-- group header -->
      <div class="fragment-group-header d-flex align-center px-3 py-2">
        <span class="font-weight-bold">{{ group.name }}</span>
        <v-spacer />
        <v-chip size="small" color="primary" variant="flat">
          {{ instanceCount(group) }} {{ instanceCount(group) === 1 ? 'instance' : 'instances' }}
        </v-chip>
      </div>

      <v-data-table-virtual
        :id="`dynamic-fragment-operations-table-${group.fragmentId}`"
        v-model:expanded="expandedRows"
        :headers="headers"
        :items="rowsFor(group)"
        item-value="key"
        density="compact"
      >
        <template #item.data-table-expand="{ item }">
          <div class="py-1">
            <v-btn
              :id="`dynamic-fragment-operations-configure-${item.key}`"
              size="small"
              variant="tonal"
              prepend-icon="mdi-cog"
              :disabled="!availability(item).allowed"
              @click="toggleExpandedRow(item.key)"
            >
              Configure
            </v-btn>
            <div v-if="!availability(item).allowed" class="availability-reason mt-1">
              <v-icon icon="mdi-information-outline" size="x-small" />
              {{ availability(item).reason }}
            </div>
          </div>
        </template>

        <template #item.result="{ item }">
          <v-progress-circular v-if="item.loading" indeterminate size="20" />
          <v-chip
            v-else
            :color="getResultColor(item.result)"
            :prepend-icon="getResultIcon(item.result)"
            size="small"
          >
            {{ item.result }}
          </v-chip>
        </template>

        <template #expanded-row="{ columns, item }">
          <tr>
            <td :colspan="columns.length">
              <v-form
                :ref="(el) => setFormRef(item.key, el)"
                class="py-2"
                @submit.prevent="run(item, group)"
              >
                <!-- who this runs as (filled into "$OPERATOR_ID") -->
                <div
                  v-if="usesOperatorId(item)"
                  :id="`dynamic-fragment-operations-operator-${item.key}`"
                  class="d-flex align-center mb-3"
                >
                  <span class="text-medium-emphasis mr-2">Operator</span>
                  <v-chip v-if="currentOperator" color="primary" size="small" prepend-icon="mdi-headset">
                    {{ currentOperator.label }}
                  </v-chip>
                  <span v-else class="availability-reason">
                    <v-icon icon="mdi-alert-outline" size="x-small" />
                    Couldn't determine your operator id
                  </span>
                </div>

                <!-- which instance (delete / operate only) -->
                <v-select
                  v-if="item.kind !== 'create'"
                  :id="`dynamic-fragment-operations-instance-${item.key}`"
                  v-model="selectedInstance[item.key]"
                  :items="instancesFor(group)"
                  item-title="label"
                  item-value="id"
                  label="Instance"
                  :hint="`Choose which ${group.name} to ${item.kind === 'delete' ? 'remove' : 'use'}`"
                  persistent-hint
                  :rules="[(v: string) => !!v || 'Select an instance']"
                  variant="solo"
                  density="compact"
                  class="mb-2"
                />

                <template
                  v-for="(elements, fragmentId) in item.fragmentOperations"
                  :key="fragmentId"
                >
                  <template v-for="(statements, elementId) in elements" :key="elementId">
                    <v-row class="ml-1 mr-2 mt-2 mb-1" align="center">
                      {{ elementId }}
                      <v-chip class="ml-2" size="x-small">{{ fragmentId }}</v-chip>
                    </v-row>

                    <template v-for="(statement, i) in statements" :key="i">
                      <PropertyFormInput
                        v-if="'property' in statement && circuitProperties[statement.property]"
                        v-model="formData[item.key][`${elementId}.${statement.property}`]"
                        :property="circuitProperties[statement.property].args"
                      />
                      <PropertyFormInput
                        v-if="'command' in statement && circuitProperties[statement.command]"
                        v-model="formData[item.key][`${elementId}.${statement.command}`]"
                        :property="circuitProperties[statement.command].args"
                      />
                    </template>
                  </template>
                </template>

                <v-row class="mt-2 mb-1 mr-1">
                  <v-spacer />
                  <v-btn
                    :id="`dynamic-fragment-operations-cancel-${item.key}`"
                    size="small"
                    variant="flat"
                    color="grey"
                    prepend-icon="mdi-close"
                    class="mr-2"
                    @click="toggleExpandedRow(item.key)"
                  >
                    Cancel
                  </v-btn>
                  <v-btn
                    :id="`dynamic-fragment-operations-run-${item.key}`"
                    size="small"
                    color="primary"
                    prepend-icon="mdi-play"
                    type="submit"
                    :loading="item.loading"
                  >
                    Run
                  </v-btn>
                </v-row>
              </v-form>
            </td>
          </tr>
        </template>
      </v-data-table-virtual>
    </div>
  </div>
</template>

<script setup lang="ts">
import { useNotificationStore } from '@babcock/common-components'
import { computed, ref, toRaw, watch } from 'vue'

import { FormData } from '@/types/FormData'
import { createFragment, deleteFragment } from '../../api/requests'
import { OperationResult } from '../../types/OperationResult'
import { createCircuitOperationRequest } from '../../utils/CircuitOperationRequest'
import type { CircuitTemplate } from '@/api/generated/circuit-manager'
import {
  CircuitFragmentInstance,
  DynamicFragmentGroup,
  DynamicFragmentOperation,
  FragmentOperations,
  getDynamicFragmentGroups,
  getFragmentInstances,
  getOperationAvailability,
} from '../../utils/templateFragments'
import { OPERATOR_ID_PLACEHOLDER, useCurrentOperator } from '../../utils/useCurrentOperator'
import PropertyFormInput from '../common/PropertyFormInput.vue'

const props = withDefaults(
  defineProps<{
    circuitId: string
    template: CircuitTemplate
    /** NEW: the circuit's current fragment instances (circuit.fragments) */
    fragments?: CircuitFragmentInstance[]
  }>(),
  { fragments: () => [] },
)

const emit = defineEmits<{ updated: [] }>()

interface Row extends DynamicFragmentOperation {
  /** unique per table row: `${fragmentId}:${operationId}` */
  key: string
  result: OperationResult
  loading: boolean
}

const notificationStore = useNotificationStore()

const headers = [
  { title: 'Operation name', key: 'name' },
  { title: 'Description', key: 'description' },
  { title: 'Actions', key: 'data-table-expand', width: '280px' },
  { title: 'Result', key: 'result' },
]

const circuitProperties = computed<NonNullable<CircuitTemplate['circuitProperties']>>(
  () => props.template?.circuitProperties ?? {},
)

const groups = ref<DynamicFragmentGroup[]>([])
const rows = ref<Record<string, Row>>({})
const formData = ref<Record<string, FormData>>({})
/** Minimal shape of a VForm instance: only validate() is used. */
interface FormRef {
  validate: () => Promise<{ valid: boolean }>
}

/** v-form instance per row, used to call validate() before Run. */
const forms = ref<Record<string, FormRef | null>>({})

function setFormRef(key: string, el: unknown) {
  forms.value[key] = (el as FormRef | null) ?? null
}
const expandedRows = ref<string[]>([])
const selectedInstance = ref<Record<string, string | undefined>>({})

/** The logged-in user's operator id, used wherever the template says "$OPERATOR_ID". */
const { currentOperator } = useCurrentOperator()

/** Whether any parameter of this operation is the "$OPERATOR_ID" placeholder. */
function usesOperatorId(item: Row): boolean {
  return containsPlaceholder(formData.value[item.key], OPERATOR_ID_PLACEHOLDER)
}

function containsPlaceholder(value: unknown, placeholder: string): boolean {
  if (value === placeholder) return true
  if (Array.isArray(value)) return value.some((v) => containsPlaceholder(v, placeholder))
  if (value && typeof value === 'object') {
    return Object.values(value).some((v) => containsPlaceholder(v, placeholder))
  }
  return false
}

/** Copy of `value` with every `placeholder` string replaced by `replacement`. */
function replacePlaceholder<T>(value: T, placeholder: string, replacement: string): T {
  if (value === placeholder) return replacement as T
  if (Array.isArray(value)) {
    return value.map((v) => replacePlaceholder(v, placeholder, replacement)) as T
  }
  if (value && typeof value === 'object') {
    return Object.fromEntries(
      Object.entries(value).map(([k, v]) => [k, replacePlaceholder(v, placeholder, replacement)]),
    ) as T
  }
  return value
}

// Rebuild when the template's fragments / operations change (including after it loads).
watch(
  () => getDynamicFragmentGroups(props.template),
  (newGroups) => {
    groups.value = newGroups
    const newRows: Record<string, Row> = {}
    const newForm: Record<string, FormData> = {}
    newGroups.forEach((g) =>
      g.operations.forEach((op) => {
        const key = `${g.fragmentId}:${op.id}`
        newRows[key] = { ...op, key, result: OperationResult.NOT_RUN, loading: false }
        newForm[key] = initialFormData(op.fragmentOperations)
      }),
    )
    rows.value = newRows
    formData.value = newForm
  },
  { immediate: true },
)

function rowsFor(group: DynamicFragmentGroup): Row[] {
  return group.operations.map((op) => rows.value[`${group.fragmentId}:${op.id}`]).filter(Boolean)
}

function instancesFor(group: DynamicFragmentGroup) {
  return getFragmentInstances(props.fragments, group)
}

function instanceCount(group: DynamicFragmentGroup): number {
  return instancesFor(group).length
}

function availability(item: Row) {
  const group = groups.value.find((g) => g.fragmentId === item.fragmentId)
  if (!group) return { allowed: false, reason: 'Unknown fragment' }
  if (item.kind === 'operate') {
    return { allowed: false, reason: 'Instance operations are not supported yet' }
  }
  if (usesOperatorId(item) && !currentOperator.value) {
    return { allowed: false, reason: "Couldn't determine your operator id" }
  }
  return getOperationAvailability(item.kind, instanceCount(group))
}

/** Start each field from the template's values, keyed `${elementId}.${property|command}`. */
function initialFormData(fragmentOperations: FragmentOperations): FormData {
  const data: FormData = {}
  Object.values(fragmentOperations).forEach((elements) => {
    Object.entries(elements ?? {}).forEach(([elementId, statements]) => {
      ;(statements ?? []).forEach((statement) => {
        if ('property' in statement) {
          data[`${elementId}.${statement.property}`] = structuredClone(toRaw(statement.value))
        } else if ('command' in statement) {
          data[`${elementId}.${statement.command}`] = structuredClone(toRaw(statement.parameters))
        }
      })
    })
  })
  return data
}

function toggleExpandedRow(key: string) {
  expandedRows.value = expandedRows.value.includes(key)
    ? expandedRows.value.filter((r) => r !== key)
    : [...expandedRows.value, key]
}

async function run(item: Row, group: DynamicFragmentGroup) {
  if (!availability(item).allowed) return

  const { valid } = (await forms.value[item.key]?.validate()) ?? { valid: true }
  if (!valid) return

  item.loading = true
  try {
    // { fragment: { element: { … } } }, same shape as circuit operations
    const values = currentOperator.value
      ? replacePlaceholder(formData.value[item.key], OPERATOR_ID_PLACEHOLDER, currentOperator.value.id)
      : formData.value[item.key]
    const request = createCircuitOperationRequest(item.fragmentOperations, values)

    let status: number
    if (item.kind === 'create') {
      status = await createFragment(props.circuitId, group.fragmentId, request)
    } else {
      const instanceId = selectedInstance.value[item.key]
      if (!instanceId) return
      status = await deleteFragment(props.circuitId, instanceId, request)
    }

    item.result = status >= 200 && status < 300 ? OperationResult.SUCCESS : OperationResult.FAILURE

    if (item.result === OperationResult.SUCCESS) {
      toggleExpandedRow(item.key)
      selectedInstance.value[item.key] = undefined
      emit('updated') // CircuitDetails reloads the circuit → fragments / counts refresh
    }
  } catch (error: unknown) {
    item.result = OperationResult.FAILURE
    const message = error instanceof Error ? error.message : String(error)
    notificationStore.error(`${item.name} failed: ${message}`)
    console.error(error)
  } finally {
    item.loading = false
  }
}

// Same chip look as CircuitOperations.vue. Swap for its helpers if they're exported.
function getResultColor(result: OperationResult): string {
  switch (result) {
    case OperationResult.SUCCESS:
      return 'success'
    case OperationResult.FAILURE:
      return 'error'
    default:
      return ''
  }
}

function getResultIcon(result: OperationResult): string {
  switch (result) {
    case OperationResult.SUCCESS:
      return 'mdi-check-circle'
    case OperationResult.FAILURE:
      return 'mdi-close-circle'
    default:
      return ''
  }
}
</script>

<style scoped>
.fragment-group-header {
  background: rgba(0, 0, 0, 0.04);
  border-bottom: 1px solid rgba(0, 0, 0, 0.12);
}
.availability-reason {
  font-size: 12px;
  color: rgb(var(--v-theme-warning));
}
</style>
