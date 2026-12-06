(() => {
  const key = 'sumer_auth_session';
  let queue = Promise.resolve();
  const read = () => {
    try { return JSON.parse(localStorage.getItem(key)); }
    catch { return null; }
  };
  function save(session) {
    const expiresAt = Number(session.expires_at) || Math.floor(Date.now() / 1000) + Number(session.expires_in);
    const stored = { ...session, expires_at: expiresAt };
    localStorage.setItem(key, JSON.stringify(stored));
    return stored;
  }
  function expired() {
    return Object.assign(new Error('انتهت جلسة الدخول. سجّل الدخول مجددًا.'), { signInRequired: true });
  }
  function valid(session, expectedUser) {
    return session?.access_token && session.user?.id && (!expectedUser || session.user.id === expectedUser);
  }
  function ensure(url, apiKey, expectedUser, rejectedToken) {
    const refresh = async () => {
      const session = read();
      if (!valid(session, expectedUser)) throw expired();
      if (session.expires_at * 1000 > Date.now() + 60000 && session.access_token !== rejectedToken) return session;
      if (!session.refresh_token) throw expired();
      let response;
      try {
        response = await fetch(url + '/auth/v1/token?grant_type=refresh_token', {
          method: 'POST',
          headers: { apikey: apiKey, 'Content-Type': 'application/json' },
          body: JSON.stringify({ refresh_token: session.refresh_token })
        });
      } catch {
        if (session.expires_at * 1000 > Date.now() && !rejectedToken && read()?.access_token === session.access_token) return session;
        throw new Error('تعذر تجديد الجلسة. تحقق من الإنترنت وحاول مرة ثانية.');
      }
      const data = await response.json().catch(() => null);
      const latest = read();
      if (latest?.access_token !== session.access_token || latest?.refresh_token !== session.refresh_token) {
        if (valid(latest, expectedUser) && latest.user.id === session.user.id &&
            latest.expires_at * 1000 > Date.now() && latest.access_token !== rejectedToken) return latest;
        throw expired();
      }
      if (!response.ok) {
        if (['refresh_token_not_found','refresh_token_already_used','session_not_found','session_expired','user_not_found','user_banned'].includes(data?.code) || response.status === 401) throw expired();
        if (session.expires_at * 1000 > Date.now() && !rejectedToken) return session;
        throw new Error('تعذر تجديد الجلسة مؤقتًا. حاول مرة ثانية.');
      }
      if (!valid(data, session.user.id) || !data.refresh_token) throw expired();
      return save(data);
    };
    const run = () => navigator.locks?.request ? navigator.locks.request(key, refresh) : refresh();
    const next = queue.then(run, run);
    queue = next.catch(()=>{});
    return next;
  }
  async function authenticatedFetch(url, apiKey, path, options = {}, expectedUser) {
    const actor = expectedUser || read()?.user?.id;
    const session = await ensure(url, apiKey, actor);
    const send = active => {
      if (read()?.user?.id !== actor) throw expired();
      const headers = new Headers(options.headers);
      headers.set('apikey', apiKey);
      headers.set('Authorization', 'Bearer ' + active.access_token);
      return fetch(url + path, { ...options, headers });
    };
    const response = await send(session);
    if (response.status !== 401 || options.signal?.aborted) return response;
    const error = await response.clone().json().catch(() => null);
    // PostgREST rejects this token before executing an RPC or table write.
    if (error?.code !== 'PGRST301' || !/expir/i.test(error.message || '')) return response;
    return send(await ensure(url, apiKey, actor, session.access_token));
  }
  window.SumerSession = { read, save, ensure, fetch: authenticatedFetch };
})();
