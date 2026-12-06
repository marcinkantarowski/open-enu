<script setup lang="ts">
/**
 * One tenant, with the two things an operator actually comes here to do:
 * suspend it, and look at it through a member's eyes.
 */
interface Member {
  /** The USER's id - what the impersonation endpoint expects. */
  id: string
  email: string
  displayName: string | null
  role: string
  status: string
}

interface TenantDetail {
  id: string
  slug: string
  name: string
  status: string
  defaultLocale: string
  members: Member[]
}

const api = useApi()
const route = useRoute()
const toast = useToast()
const { t } = useI18n()
const label = useLabel()
const { public: cfg } = useRuntimeConfig()

const id = computed(() => String(route.params.id))

const { data, pending, refresh } = await useAsyncData(
  () => `manager-tenant-${id.value}`,
  () => api.get<TenantDetail>(`/api/manager/tenants/${id.value}`),
)

const busy = ref(false)

// Both ask first, in the product's own dialog (no system confirm()): the
// browser's box blocks the page, speaks the browser's language and ignores the theme.
const suspending = ref(false)
const viewing = ref<Member | null>(null)

async function suspend() {
  suspending.value = false
  busy.value = true

  try {
    await api.post(`/api/manager/tenants/${id.value}/suspend`)
    toast.success(t('manager.suspended'))
    await refresh()
  } catch (error) {
    toast.error((error as Error).message)
  } finally {
    busy.value = false
  }
}

/**
 * Open the tenant app as this member.
 *
 * The session travels in the URL **fragment**, which is never sent to a server:
 * it stays out of access logs, out of `Referer` on the next navigation, and out
 * of anything sitting in front of the app. A query string would be in all three.
 *
 * The console does not render tenant screens itself - it hands the tenant app a
 * genuine `aud: app` token and gets out of the way.
 */
async function viewAs(member: Member) {
  viewing.value = null
  try {
    const session = await api.post<Record<string, unknown>>(
      `/api/manager/tenants/${id.value}/users/${member.id}/impersonate`,
    )

    const handoff = encodeURIComponent(btoa(JSON.stringify(session)))
    window.open(`${String(cfg.appUrl)}/impersonate#${handoff}`, '_blank', 'noopener')
  } catch (error) {
    toast.error((error as Error).message)
  }
}
</script>

<template>
  <div class="flex flex-col gap-6">
    <div class="flex items-start justify-between gap-4">
      <div>
        <NuxtLink to="/" class="text-xs text-fg-muted hover:underline">← {{ t('manager.tenants') }}</NuxtLink>
        <h1 class="text-lg font-semibold text-fg">{{ data?.name ?? '-' }}</h1>
        <p class="font-mono text-xs text-fg-muted">
          {{ data?.slug }} · <span data-testid="tenant-id">{{ data?.id }}</span>
        </p>
      </div>

      <div class="flex items-center gap-2">
        <!-- The two screens that ask for a tenant id, opened with this one's. -->
        <NuxtLink :to="`/flags?tenant=${id}`" class="text-sm text-accent-700 hover:underline" data-testid="tenant-flags">{{ t('manager.flags') }}</NuxtLink>
        <NuxtLink :to="`/audit?tenant=${id}`" class="text-sm text-accent-700 hover:underline" data-testid="tenant-audit">{{ t('manager.audit') }}</NuxtLink>
        <UiButton
          v-if="data && data.status !== 'suspended'"
          variant="danger"
          :loading="busy"
          data-testid="tenant-suspend"
          @click="suspending = true"
        >
          {{ t('manager.suspend') }}
        </UiButton>
      </div>
    </div>

    <UiCard :title="t('manager.members')" :description="t('manager.membersHint')">
      <UiTable
        :columns="[
          { key: 'email', label: t('auth.email') },
          { key: 'displayName', label: t('manager.name') },
          { key: 'role', label: t('manager.role') },
          { key: 'status', label: t('manager.status') },
          { key: 'actions', label: '' },
        ]"
        :rows="data?.members ?? []"
        :loading="pending"
        :empty-title="t('manager.noMembers')"
      >
        <template #cell-role="{ row }">{{ label('manager.roleKey', String(row.role)) }}</template>

        <template #cell-status="{ row }">{{ label('manager.accountStatus', String(row.status)) }}</template>

        <template #cell-actions="{ row }">
          <UiButton size="sm" data-testid="impersonate" @click="viewing = row">
            {{ t('manager.viewAs') }}
          </UiButton>
        </template>
      </UiTable>
    </UiCard>

    <!-- What each module knows about this tenant - its balance, its limits, its
         pending requests - added by the module, without this page learning that
         the module exists. Rendered once the tenant is known to exist. -->
    <InjectionPoint v-if="data" name="manager.tenant" :context="{ tenantId: data.id }" />

    <UiDialog v-model:open="suspending" :title="t('manager.suspend')" size="sm">
      <p class="text-sm" data-testid="tenant-suspend-dialog">{{ t('manager.suspendConfirm', { name: data?.name ?? '' }) }}</p>
      <template #footer>
        <UiButton data-testid="tenant-suspend-cancel" @click="suspending = false">{{ t('common.cancel') }}</UiButton>
        <UiButton variant="danger" data-testid="tenant-suspend-confirm" @click="suspend">{{ t('manager.suspend') }}</UiButton>
      </template>
    </UiDialog>

    <UiDialog :open="viewing !== null" :title="t('manager.viewAs')" size="sm" @update:open="viewing = null">
      <p class="text-sm" data-testid="impersonate-dialog">{{ viewing ? t('manager.impersonateConfirm', { email: viewing.email }) : '' }}</p>
      <template #footer>
        <UiButton data-testid="impersonate-cancel" @click="viewing = null">{{ t('common.cancel') }}</UiButton>
        <UiButton variant="primary" data-testid="impersonate-confirm" @click="viewing && viewAs(viewing)">{{ t('manager.viewAs') }}</UiButton>
      </template>
    </UiDialog>
  </div>
</template>
