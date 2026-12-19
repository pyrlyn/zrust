" A new function name on every run rules out a response for the file on disk.
set nomore noswapfile
try
  edit probe.rs
  call setline(1, 'fn ' . $PROBE_SYMBOL . '() {}')
  let s:start = reltime()
  let s:job = job_start([$PROBE_SERVER], #{in_mode: 'lsp', out_mode: 'lsp', err_io: 'file', err_name: $PROBE_LOG})
  let s:channel = job_getchannel(s:job)
  let s:params = #{processId: getpid(), rootUri: $PROBE_ROOT, capabilities: {},
        \ initializationOptions: #{checkOnSave: v:false, cargo: #{sysroot: v:null}}}
  let s:hello = ch_evalexpr(s:channel, #{method: 'initialize', params: s:params}, #{timeout: 60000})
  let s:version = s:hello.result.serverInfo.version
  let s:init = reltime()
  if split(s:version)[0] !=# $PROBE_VERSION
    throw 'Unexpected server version ' . s:version
  endif
  call ch_sendexpr(s:channel, #{method: 'initialized', params: {}})
  let s:doc = #{uri: $PROBE_ROOT . '/probe.rs', version: 1, languageId: 'rust', text: join(getline(1, '$'), "\n") . "\n"}
  call ch_sendexpr(s:channel, #{method: 'textDocument/didOpen', params: #{textDocument: s:doc}})
  let s:request = #{method: 'textDocument/documentSymbol', params: #{textDocument: #{uri: s:doc.uri}}}
  let s:symbols = ch_evalexpr(s:channel, s:request, #{timeout: 15000}).result
  if len(s:symbols) != 1 || s:symbols[0].name !=# $PROBE_SYMBOL || s:symbols[0].kind != 12
    throw 'Unexpected symbol result ' . string(s:symbols)
  endif
  let s:request_time = reltimefloat(reltime(s:init))
  let s:row = #{init: reltimefloat(reltime(s:start, s:init)), request: s:request_time, version: s:version, symbol: s:symbols[0].name, kind: s:symbols[0].kind}
  call writefile([json_encode(s:row)], '/dev/stdout')
  let s:shutdown = ch_evalexpr(s:channel, #{method: 'shutdown', params: v:null}, #{timeout: 5000})
  if !has_key(s:shutdown, 'result')
    throw 'LSP shutdown failed'
  endif
  call ch_sendexpr(s:channel, #{method: 'exit'})
  call ch_close_in(s:channel)
  let s:stop = reltime()
  while job_status(s:job) ==# 'run' && reltimefloat(reltime(s:stop)) < 5
    sleep 5m
  endwhile
  if job_status(s:job) !=# 'dead' || job_info(s:job).exitval != 0
    throw 'LSP process did not exit cleanly'
  endif
catch
  call writefile([v:throwpoint, v:exception], '/dev/stderr')
  cquit
endtry
qa!
