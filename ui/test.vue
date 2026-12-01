import type { Property } from '../../api/generated/property-service'

/** One input in a row's form. */
interface FormField {
fragmentId: string
elementId: string
/** formData key: `${elementId}.${property|command}` */
key: string
property: Property
}

/** Fields to render for an operation; skips statements with no `args` in circuitProperties. */
function fieldsFor(item: Row): FormField[] {
const fields: FormField[] = []
Object.entries(item.fragmentOperations).forEach(([fragmentId, elements]) => {
Object.entries(elements ?? {}).forEach(([elementId, statements]) => {
;(statements ?? []).forEach((statement) => {
const name = 'property' in statement ? statement.property : statement.command
const args = name ? circuitProperties.value[name]?.args : undefined
if (name && args) {
fields.push({ fragmentId, elementId, key: `${elementId}.${name}`, property: args })
}
})
})
})
return fields
}



<template v-for="field in fieldsFor(item)" :key="field.key">
  <v-row class="ml-1 mr-2 mt-2 mb-1" align="center">
    {{ field.elementId }}
    <v-chip class="ml-2" size="x-small">{{ field.fragmentId }}</v-chip>
  </v-row>
  <PropertyFormInput
      v-model="formData[item.key][field.key]"
      :property="field.property"
  />
</template>
