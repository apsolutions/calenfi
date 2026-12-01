package ru.apsolutions.calenfi

/** Shared by UI and headless Flutter engines. Access only on the main thread. */
internal class AccountSyncCoordinator {
    private data class Request(val account: String, val owner: Any, val token: String, val grant: () -> Unit)
    private val holders = mutableMapOf<String, Request>()
    private val waiting = mutableListOf<Request>()

    fun acquire(account: String, owner: Any, token: String, grant: () -> Unit) {
        val request = Request(account, owner, token, grant)
        waiting.add(request)
        advance()
    }

    fun release(account: String, owner: Any, token: String) {
        val holder = holders[account] ?: return
        if (holder.owner !== owner || holder.token != token) return
        holders.remove(account)
        advance()
    }

    fun dropOwner(owner: Any) {
        waiting.removeAll { it.owner === owner }
        val accounts = holders.filterValues { it.owner === owner }.keys.toList()
        accounts.forEach { holders.remove(it) }
        advance()
    }

    private fun advance() {
        // Different accounts can run concurrently on one Drift connection.
        // Do not start another engine's batch until the current owner drains.
        val owner = holders.values.firstOrNull()?.owner ?: waiting.firstOrNull()?.owner ?: return
        for (request in waiting.toList()) {
            if (request.owner !== owner) break
            if (holders.containsKey(request.account)) continue
            waiting.remove(request)
            holders[request.account] = request
            request.grant()
        }
    }
}
