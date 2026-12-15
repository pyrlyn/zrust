" The first correct definition across files of a real workspace, then the server's own report that it is fully ready.
set nomore noswapfile
let s:ready = {}
func s:Message(channel, message) abort
  if get(a:message, 'method', '') ==# 'experimental/serverStatus' && a:message.params.quiescent
    let s:ready = extend({'at': reltimefloat(reltime(s:start))}, a:message.params)
  endif
endfunc
try
  execute 'edit' fnameescape($PROBE_FILE)
  let s:line = search('rust_analyzer::version()', 'w') - 1
  let s:column = match(getline(s:line + 1), 'version()')
  let s:uri = $PROBE_ROOT . '/' . $PROBE_FILE
  let s:start = reltime()
  let s:job = job_start([$PROBE_SERVER], #{in_mode: 'lsp', out_mode: 'lsp', err_io: 'file', err_name: $PROBE_LOG, out_cb: function('s:Message')})
  let s:channel = job_getchannel(s:job)
  let s:params = #{processId: getpid(), rootUri: $PROBE_ROOT,
        \ capabilities: #{experimental: #{serverStatusNotification: v:true}},
        \ initializationOptions: json_decode($PROBE_OPTIONS)}
  let s:hello = ch_evalexpr(s:channel, #{method: 'initialize', params: s:params}, #{timeout: 60000})
  if split(s:hello.result.serverInfo.version)[0] !=# $PROBE_VERSION
    throw 'Unexpected server version ' . s:hello.result.serverInfo.version
  endif
  let s:init = reltimefloat(reltime(s:start))
  call ch_sendexpr(s:channel, #{method: 'initialized', params: {}})
  let s:doc = #{uri: s:uri, version: 1, languageId: 'rust', text: join(getline(1, '$'), "\n") . "\n"}
  call ch_sendexpr(s:channel, #{method: 'textDocument/didOpen', params: #{textDocument: s:doc}})
  let s:where = #{textDocument: #{uri: s:uri}, position: #{line: s:line, character: s:column}}
  let s:limit = str2float($PROBE_TIMEOUT)
  let s:definition = -1.0
  while s:definition < 0
    let s:answer = ch_evalexpr(s:channel, #{method: 'textDocument/definition', params: s:where}, #{timeout: 60000})
    " Until the workspace is loaded the server answers with nothing or asks to be called again.
    let s:found = type(s:answer) == v:t_dict ? get(s:answer, 'result', v:null) : v:null
    if type(s:found) == v:t_list && !empty(s:found)
      let s:target = s:found[0]
      if len(s:found) != 1 || s:target.uri !=# $PROBE_ROOT . '/' . $PROBE_TARGET
            \ || s:target.range.start.line != str2nr($PROBE_LINE)
        throw 'Unexpected definition ' . string(s:found)
      endif
      let s:definition = reltimefloat(reltime(s:start))
    elseif reltimefloat(reltime(s:start)) > s:limit
      throw 'No definition: ' . string(s:answer)
    else
      sleep 10m
    endif
  endwhile
  call writefile([json_encode(#{init: s:init, definition: s:definition})], '/dev/stdout')
  while empty(s:ready)
    if reltimefloat(reltime(s:start)) > s:limit || job_status(s:job) !=# 'run'
      throw 'The server never reported that it is ready'
    endif
    sleep 10m
  endwhile
  call writefile([json_encode(#{ready: s:ready.at, health: s:ready.health})], '/dev/stdout')
  call ch_evalexpr(s:channel, #{method: 'shutdown', params: v:null}, #{timeout: 15000})
  call ch_sendexpr(s:channel, #{method: 'exit'})
catch
  call writefile([v:throwpoint, v:exception], '/dev/stderr')
  cquit
endtry
qa!
