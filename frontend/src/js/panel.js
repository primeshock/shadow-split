'use strict';
const UIV='__UIV__';
/* ---------- user UI preferences (stored in this browser) ---------- */
const UI_DEF={theme:'dark',pal:'default',blur:14,cblur:14,glass:100,bg:100,anim:true,speed:1,grid:true,radius:16,compact:false,shine:true,shineAmt:70};
let UI=Object.assign({},UI_DEF);
try{const j=JSON.parse(localStorage.getItem('ui')||'null');if(j&&typeof j==='object'){Object.assign(UI,j);if(j.cblur==null&&j.blur!=null)UI.cblur=j.blur}else{const th=localStorage.getItem('theme');if(th==='light'||th==='dark')UI.theme=th}}catch(e){}
/* Colour palettes (Settings > Appearance > Colour palette, and the Ctrl+K palette picker) */
const PAL={
  default:{g:['#6366f1','#a78bfa'],g2:['#818cf8','#c4b5fd'],c:['#2a2d8a','#3b2f8f','#4c1d95','#581c87']},
  pink:{g:['#ff6fae','#a855f7'],g2:['#3b82f6','#7dd3fc'],c:['#1d2a8a','#3a1d7a','#2b1160','#5a1226']},
  ocean:{g:['#38bdf8','#6366f1'],g2:['#06b6d4','#67e8f9'],c:['#0b4f8a','#1d4ed8','#0e7490','#134e4a']},
  emerald:{g:['#34d399','#22c55e'],g2:['#10b981','#6ee7b7'],c:['#065f46','#14532d','#134e4a','#1e3a8a']},
  sunset:{g:['#fb923c','#f43f5e'],g2:['#f97316','#fcd34d'],c:['#7c2d12','#9f1239','#581c87','#78350f']},
  mono:{g:['#94a3b8','#64748b'],g2:['#64748b','#cbd5e1'],c:['#334155','#1e293b','#27272a','#3f3f46']}
};
/* Per-theme glass tint presets (dark/light), combined with the Settings > Appearance glass-opacity slider */
const GLASS={dark:{g1:[24,29,48,.72],g2:[13,16,32,.62]},light:{g1:[240,243,249,.82],g2:[231,235,244,.66]}};
/* Theme resolution + apply: dark/light/auto, palette, blur, glass, radius -> CSS vars */
function effTheme(){return UI.theme==='auto'?((window.matchMedia&&matchMedia('(prefers-color-scheme: light)').matches)?'light':'dark'):UI.theme}
function saveUI(){try{localStorage.setItem('ui',JSON.stringify(UI))}catch(e){}}
function applyUI(){
  const r=document.documentElement,st=r.style,th=effTheme();
  r.setAttribute('data-theme',th);
  const pal=PAL[UI.pal]||PAL.default;
  st.setProperty('--grad','linear-gradient(135deg,'+pal.g[0]+','+pal.g[1]+')');
  st.setProperty('--pa',pal.g[0]);st.setProperty('--pb',pal.g[1]);   // palette colours for buttons / accents (CSS derives the rest)
  st.setProperty('--acc2',th==='light'?'color-mix(in srgb,'+pal.g[0]+' 62%,#101426)':pal.g2[1]);   // accent text: readable on the theme
  st.setProperty('--grad2','linear-gradient(135deg,'+pal.g2[0]+','+pal.g2[1]+')');
  st.setProperty('--acc',pal.g[0]);
  pal.c.forEach((c,i)=>st.setProperty('--c'+(i+1),c));
  st.setProperty('--ub',UI.blur+'px');
  st.setProperty('--ubc',UI.cblur+'px');
  const gl=GLASS[th],f=UI.glass/100,rg=a=>'rgba('+a[0]+','+Math.round(a[1])+','+Math.round(a[2])+','+Math.max(.12,Math.min(.98,a[3]*f)).toFixed(3)+')';
  const sh=UI.shine?Math.min(1,Math.max(0,(+UI.shineAmt||0)/100)):0;   // shine 0 = a flat tint (no lighter top-left corner)
  const mixc=(a,b,k)=>a.map((v,i)=>v+(b[i]-v)*k);
  st.setProperty('--g1',rg(mixc(gl.g2,gl.g1,sh)));st.setProperty('--g2',rg(gl.g2));
  st.setProperty('--ush',UI.shine?(Math.max(0,Math.min(150,+UI.shineAmt||0))/100).toFixed(2):'0');   // one control for every white highlight on the boxes
  st.setProperty('--ubg',(UI.bg/100).toFixed(2));
  st.setProperty('--ugrid',UI.grid?'1':'0');
  st.setProperty('--uspd',String(UI.speed));
  st.setProperty('--uplay',UI.anim?'running':'paused');
  st.setProperty('--r',UI.radius+'px');
  r.classList.toggle('compact',!!UI.compact);
}
applyUI();
try{matchMedia('(prefers-color-scheme: light)').addEventListener('change',()=>{if(UI.theme==='auto')applyUI()})}catch(e){}
/* ---------- i18n ---------- */
const TR = {
/* English strings */
en: {
 ev_tab:'Events', upd_failed:'update failed - see the log below', ui_title:'Appearance & UI', ui_shine:'Shine (white highlight gradient on boxes)', ui_shine_amt:'Shine strength', ui_hint:'Visual preferences for this browser only (saved locally). Changes apply instantly.', ui_theme:'Theme', ui_pal:'Colour palette', ui_blur:'Menu & header blur', ui_cblur:'Box (card) blur', ui_glass:'Glass opacity', ui_bg:'Background colour strength', ui_radius:'Corner roundness', ui_speed:'Background motion speed', ui_anim:'Animate background', ui_grid:'Show grid', ui_compact:'Compact cards', ui_reset:'Reset to defaults', th_dark:'Dark', th_light:'Light', th_auto:'Auto (system)', pal_default:'Blue', pal_pink:'Pink / Purple', pal_ocean:'Ocean', pal_emerald:'Emerald', pal_sunset:'Sunset', pal_mono:'Mono', sp_slow:'Slow', sp_norm:'Normal', sp_fast:'Fast', remember:'Keep me signed in on this device (30 days)', sec_general:'General', sec_addr:'Addresses', sec_port:'Ports & interface', sec_perf:'Performance', sec_rel:'Reliability & restart', sec_sec:'Security', f_autorestart:'Auto-restart', h_autorestart:'What systemd does if the tunnel process exits', f_lossdec:'Window kept after a fast retransmit (%)', h_lossdec:'50 = the default (the window is halved on loss). 60-80 keeps more speed on noisy lines that lose packets without being congested; timeouts are not softened. Needs a core that supports it (older cores ignore it). Set it on the SENDING side of the traffic you care about (the server for downloads).', f_periodic:'Scheduled restart every (hours)', h_periodic:'0 = off. For example 6 restarts this tunnel every 6 hours; it is also restarted whenever it fails, whatever this value is.', ar_fail:'On failure (default)', ar_always:'Always', ar_no:'Never', f_restartsec:'Restart delay (seconds)', link_check:'checking link…', link_ok:'link OK', link_down:'peer unreachable', pending:'pending', pending_hint:'Running, but no connection has used this tunnel since it started: the tunnel connects on the first SOCKS5 connection. Press Test on the client side to check it.', host_ping:'host ping', host_ping_hint:'Ping to the other host itself (ICMP): it shows the host is reachable, not that the tunnel is connected.', link_host_only:'peer host up, tunnel not established', hs:'handshake', no_hs:'no handshake yet', peer_panel:'peer panel', via_tunnel:'via tunnel', via_proxy:'via proxy', theme:'Theme', upd_title:'Update', upd_hint:'Rebuilds from the latest release and restarts services. Your tunnels, keys and config are kept (a backup is taken first).', upd_cur:'current', upd_new:'latest', upd_now:'Update now', upd_check:'Check for update', upd_running:'update running…', upd_avail:'update available', upd_latest:'Your version is up to date', upd_warn:'Start the update now? The panel restarts during the update and you will have to sign in again.', upd_started:'update started', upd_reconnect:'panel is restarting… reconnecting', panel_ver:'Panel version', core_commit:'Core commit', upd_built:'Built', ver_stale:'Installed build-info shows %s - the panel process may not have restarted after the last update; click Restart Panel in the top bar.', overview:'Overview', tunnels:'Tunnels', logs:'Logs', health:'Health', diagnose:'Diagnose', settings:'Settings', login:'Sign in', password:'Password', logout:'Sign out',
 restart_panel:'Restart Panel', restart_core:'Restart Core', restart_panel_warn:'Restart the web panel now? You will be disconnected for a few seconds.', restart_core_warn:'Restart every tunnel now? Active connections on all tunnels will drop briefly.', restart_core_ok:'all tunnels restarted', restart_core_part:'some tunnels failed to restart - check Diagnose',
 ps_title:'Paired panels', ps_hint:'Easiest way: on the other panel press Link on a tunnel and paste it with “Pair with a setup link” (or in Tunnels > Setup wizard): the tunnel is created with the same name if needed and both panels are paired. Tunnels on the same panel share one token; edits and agent settings go only to that tunnel’s panel. Manual pairing is for special cases.', ps_link_pair:'Pair with a setup link', ps_pair:'Pair tunnels', ps_none:'No tunnel is paired yet.', ps_unpaired:'Not paired', ps_test:'Test', ps_test_all:'Test panel', ps_unpair_all:'Unpair all', ps_reach:'reachable', ps_unreach:'unreachable', ps_token_bad:'token rejected', ps_unknown:'not checked yet', ps_last:'last sync', ps_never:'never', ps_ago:'%s ago', ps_cfg:'config', ps_agent:'agent', ps_synced:'synced', ps_failed:'failed', sec_rev_srv:'Reverse SOCKS5 (this server → Iran)', f_revlisten:'SOCKS5 listen address', h_revlisten:'Empty = off. For example 127.0.0.1:1081. Programs on this server (a Telegram bot, curl) use it as a SOCKS5 proxy; every connection travels through the tunnel and is dialed from the Iran side, which only dials the destinations in its allowlist.', f_revuser:'Proxy user (optional)', f_revpass:'Proxy password (optional)', f_revpublic:'Allow a non-local listen address', h_revpublic:'Off keeps it on loopback. Switching it on needs a user and password: anyone who can reach the port could otherwise open connections into the Iran side.', sec_rev_cli:'Reverse SOCKS5 (Iran side)', f_revallow:'Allowed destinations', h_revallow:'What the Iran side may connect to when this server asks. Type * to allow every public destination: it becomes an exit in Iran for browsing Iranian sites, but it never reaches Iran\u2019s own network (127.0.0.1, 10.x, 192.168.x ...). Or list exact host:port entries, comma or line separated (these may be local, e.g. 127.0.0.1:8000); *:443 and site.example:* also work. Empty = the feature is off.', bk_local:'Local backup copies', bk_local_hint:'The command line and the automatic backup before an update or restore write .tar.gz copies to the folder below. Turn this off to keep nothing on this server: download a backup here or let the Telegram bot send it.', bk_local_on:'Keep local backup copies on this server', bk_keep:'Keep the newest', bk_files:'Copies', bk_extra:'More copies than the limit are on disk: delete them with the button below, or run: shadowsplit backup --prune', bk_prune:'Delete old copies now', bk_prune_ask:'Delete old local backup copies now? The newest are kept while local copies are on; all of them are removed when it is off.', ps_pulled_note:'Expected: this panel cannot reach the other one directly; its changes reach it when the other panel pulls them through its tunnel.', ps_queued:'queued - the other panel pulls it through its tunnel', ps_conflict:'conflict', ps_unp:'not paired', ps_remote_missing:'the other panel has no paired tunnel with this name (names must match on both panels)', ps_remote_has:'it has', ps_remote_ok:'paired on both sides', ps_link:'Tunnel setup link (optional)', ps_link_hint:'Paste this tunnel’s setup link to pre-fill the tunnel and the peer address (check the panel port). The link is read in your browser only and is never sent.', ps_pick:'Tunnels to pair', ps_reuse:'This panel is already paired: its token and proxy are reused.', ps_need_tunnel:'Choose at least one tunnel.', ps_confirm_unpair:'Unpair %s?', ps_confirm_all:'Unpair every tunnel from this panel?', ps_via:'route', ps_direct:'direct', ps_gen_hint:'Generate a new token (then enter it on the other panel for the same tunnels)', ps_busy:'checking…', ps_peer_has:'on the other panel:',
 c_reordering:'Packet reordering', c_icmp_throttle:'ICMP throttling', c_kept:'Kept', f_reorder:'Reorder tolerance (ms)', h_reorder:'How long a gap in the packet sequence must last before it counts as loss. 0 = react at once (default). Only useful on paths that reorder packets; it slows recovery from real loss a little. The smart agent can set it for you.', ag_reorder:'Duplicates', ag_absorbed:'absorbed',
 tab_telegram:'Telegram', tg_title:'Telegram bot', tg_hint:'Control this panel (and the panels paired with it) from Telegram and get alerts. Only the chat IDs listed below get any answer; everyone else is ignored silently. Send /start to your bot, then add your numeric chat ID (for example from @userinfobot).', tg_enable:'Bot enabled', tg_token:'Bot token', tg_token_ph:'123456:ABC… from @BotFather', tg_token_set:'token saved (hidden) - type to replace it', tg_token_hint:'Kept in a private file on this server; never shown again and never logged. A password reset done through the bot appears in your Telegram chat history.', tg_proxy:'SOCKS5 proxy for Telegram', tg_proxy_on:'Use proxy', tg_proxy_use:'Use', tg_proxy_fmt:'Format: host:port (SOCKS5, no password), for example %s. The suggestion is this panel’s own tunnel SOCKS5 port; any other SOCKS5 works too.', tg_proxy_nosuggest:'Format: host:port (SOCKS5, no password), for example 127.0.0.1:1080. This node has no tunnel SOCKS5 port (only the client side of a tunnel has one), so there is nothing to suggest: leave the proxy off if Telegram is reachable directly, or enter any SOCKS5 you can reach.', tg_proxy_hint:'Optional: route the bot through a SOCKS5 proxy for api.telegram.org, for servers where Telegram is blocked. Switch it off to connect directly (the address is kept).', tg_save:'Save', tg_test:'Send test message', tg_clear_token:'Remove token', tg_confirm_clear:'Remove the saved bot token? The bot stops until you add one again.', tg_admins:'Admins', tg_admin_id:'Chat ID', tg_admin_name:'Name (optional)', tg_add:'Add admin', tg_remove:'Remove', tg_lv_view:'View', tg_lv_operate:'Operate', tg_lv_full:'Full', tg_lv_hint:'View: read only. Operate: also start/stop/restart tunnels and agent on/off/reset. Full: also restart core/panel and reset the password.', tg_status_ok:'Connected as @%s', tg_status_bad:'Not connected: %s', tg_status_none:'Not checked yet', tg_listen_off:'Not listening for commands: switch “Bot enabled” on, add an admin and a token, then Save', tg_listen_ok:'Listening for commands (last check %s s ago)', tg_listen_bad:'Cannot receive commands: %s', tg_listen_wait:'Starting to listen…', tg_test_off:'The test message was sent, but the bot is NOT listening yet: switch “Bot enabled” on and press Save', tg_unsaved:'You have unsaved changes - press Save', tg_route:'Route used', tg_admin_dup:'That chat ID is already an admin', tg_audit:'Audit log', tg_audit_empty:'Nothing yet', tg_test_ok:'Test message sent to %s admin(s)', tg_alerts_hint:'Notifications go to every admin. Turn the kinds you do not want off; the bot (Admin > Notifications) has the same switches.', bk_title:'Backup', bk_hint:'Download the configuration (tunnels with their keys, panel settings) as one file - it needs your password because it contains the keys. Keep it private. A daily copy can also be sent to Telegram (Settings > Telegram).', bk_dl:'Download backup', tg_backup:'Daily backup', tg_backup_on:'Send every day', tg_backup_hint:'Sends the configuration (tunnels, keys, panel settings) to the full admins in Telegram as a file, once a day. Nothing is kept on this server, so it never fills the disk. The file contains keys: keep it private.', tg_backup_now:'Send backup now', tg_backup_last:'Last sent', tg_backup_never:'Not sent yet', tg_backup_ok:'Backup sent to %s admin(s)', tg_notif:'Notifications', tg_notif_on:'Notifications on', tg_al_down:'Tunnel down / back up', tg_al_errors:'Errors, and the other end not answering', tg_al_agent:'Restart loops and agent rollbacks', tg_al_update:'Update results', tg_al_peer:'Peer panel unreachable', tg_traffic:'Traffic usage report', tg_tr_off:'Off', tg_tr_daily:'Daily', tg_tr_weekly:'Weekly', tg_traffic_hint:'Sends upload / download usage per tunnel since the previous report. You can also open it any time in the bot with /traffic.',
 history:'History', up24:'24 h uptime', h_up24:'Uptime 24 h', h_up7:'Uptime 7 days', h_incidents:'Incidents', h_inc_title:'Incidents (7 days)', h_avail:'Availability', h_latency:'Latency (RTT)', h_retx:'Retransmit rate', h_sess:'Sessions', h_traffic:'Traffic', h_r_1h:'1 hour', h_r_6h:'6 hours', h_r_12h:'12 hours', h_r_24h:'24 hours', h_r_72h:'72 hours', h_r_7d:'7 days', h_l_up:'up', h_l_down:'down', h_l_part:'partly', h_l_none:'no data', h_start:'Start', h_duration:'Duration', h_cause:'Probable cause', h_ongoing:'ongoing', h_none:'No incidents in the last 7 days.', h_nodata:'No history recorded yet - the monitor writes one point per minute.', h_cov:'Only %s% of this period was recorded.', hc_service_stopped:'the service was stopped', hc_restarted:'the service restarted', hc_no_handshake:'no handshake: the peer is unreachable or a key/port does not match', hc_heavy_loss:'heavy packet loss just before', hc_no_peer_packets:'no packets from the peer',
 c_now:'now', avg_win:'Avg over window', rtt:'Latency (RTT)', open_all:'Open', details:'Details', f_addr:'Address', side_collapse:'Collapse menu', tb_up:'up', tb_down:'down', nav_more:'More', tab_general:'General', tab_appearance:'Appearance', tab_panel:'Web Panel', tab_peer:'Peer Sync', tab_security:'Security', tab_update:'Update',
 panel_path:'Custom URL path (optional)', panel_path_ph:'leave empty for none', panel_path_hint:'Serve the panel under an extra secret path, e.g. https://host:port/thispath — harder to find by scanning. Empty = served at the root, as now.',
 sync_proxy:'Sync via SOCKS5 proxy (optional)', sync_proxy_ph:'e.g. 127.0.0.1:1080', sync_proxy_hint:'Last-resort SOCKS5 proxy for panel-to-panel sync only (never tunnel data). The panels try to reach each other in this order: 1) directly, 2) through a local tunnel’s own SOCKS5 proxy, 3) through this proxy. Set it for a path that still works when both the direct link and the tunnels are down. Empty = only direct and tunnel are tried.',
 clear_events:'Clear', clear_events_confirm:'Clear all recent events? This cannot be undone.',
 ag_title:'Smart agent', ag_on:'On', ag_dir:'Tunes here', ag_up:'upload (client → server)', ag_down:'download (server → client)', ag_retx:'Retransmit rate', ag_retx_hist:'Retransmit rate (last 30 min)', ag_jitter:'Jitter', ag_gaveup:'Gave up', ag_now:'Now', ag_base:'baseline', ag_strategy:'Strategy', ag_log:'Decisions', ag_reset:'Reset to baseline', ag_reset_confirm:'Restore the settings the agent started from and pause it for 30 minutes?', ag_need_core:'The installed core cannot apply settings live yet - run Update so the agent can act (until then it only observes).', ag_saved_synced:'Saved and synced with the peer panel', ag_saved_local:'Saved (no peer panel paired)', ag_saved_unsynced:'Saved here, but the peer panel did not confirm',
 st_balanced:'Balanced', st_reliability:'Reliability first', st_low_latency:'Low latency',
 c_off:'Off', c_uplink_stall:'Uplink stalled', c_not_applicable:'Not needed (TCP)', c_observe_only:'Observe only', c_service_down:'Service down', c_restart_loop:'Restart loop', c_paused:'Paused', c_settling:'Settling', c_no_metrics:'No data yet', c_idle:'Idle', c_peer_unresponsive:'Peer not answering', c_stable:'Stable', c_jitter:'Jitter', c_packet_loss:'Packet loss', c_resource_pressure:'CPU pressure', c_healthy:'Healthy', c_verifying:'Verifying', c_applied:'Applied', c_verified:'Verified', c_rollback:'Rolled back', c_manual:'Manual change', c_reset:'Reset', c_settings:'Settings', c_error:'Error',
 sy_synced:'Synced', sy_queued:'Queued (peer pulls)', sy_failed:'Peer sync failed', sy_conflict:'Sync conflict', sy_unpaired:'Not paired', sy_pending:'Sync pending',
 cert_title:'Custom SSL certificate', cert_hint:'Use a real certificate for your domain (e.g. a Let’s Encrypt cert) instead of the self-signed one, so browsers stop warning about it. Give the paths to the files as already uploaded on this server — they are copied into place and TLS is turned on. The files must be readable by root and not live under /root or /home (the panel service cannot read those two directories).', cert_path:'Certificate file path (.crt / .pem / fullchain)', cert_path_ph:'/etc/letsencrypt/live/yourdomain/fullchain.pem', key_path:'Private key file path', key_path_ph:'/etc/letsencrypt/live/yourdomain/privkey.pem', cert_apply:'Apply certificate & restart panel', cert_both_required:'Both the certificate and the key path are required.',
 diag_title:'Tunnel doctor', diag_hint:'Checks the whole tunnel path and names the setting at fault. Paste the OTHER host’s setup link for a two-sided check (ports, ICMP id, key and spoofed-IP pairing).', peer_link:'Peer setup link (optional)', run_diag:'Run diagnosis', mtu_for:'test tunnel:', diag_for:'Tunnel:', mtu_test:'MTU test', mtu_path:'path MTU', mtu_rec:'recommended', mtu_cur:'current', mtu_apply:'Apply recommended',
 dg_dl:'Download diagnostics', dg_hint:'One redacted text file (versions, health, configuration without keys, last 200 log lines, stats) to share when asking for help. Keys, tokens and password hashes are removed.', sp_title:'Speed test', sp_hint:'Downloads a file through the tunnel’s SOCKS5 port with several parallel streams. It runs only when you press the button and uses real bandwidth.', sp_url:'Test file URL (empty = default)', sp_streams:'Parallel streams', 
 tm_edit:'Label, colour, note', tm_title:'Label, colour and note', tm_hint:'Shown on this tunnel everywhere. It is synced to the paired panel, so both sides show the same (the newer edit wins).', tm_label:'Label (short)', tm_color:'Colour', tm_note:'Note', tm_none:'none', tm_c_blue:'blue', tm_c_green:'green', tm_c_amber:'amber', tm_c_red:'red', tm_c_purple:'purple', tm_c_pink:'pink', tm_c_teal:'teal', tm_synced:'Saved and sent to the paired panel', tm_local:'Saved here (the paired panel did not answer)',
 ef_all:'All levels', ef_error:'Errors', ef_warn:'Warnings', ef_info:'Info', ef_tunnel:'All tunnels', ef_search:'Search…', ef_csv:'Download CSV', ef_count:'%s of %s events', ef_empty:'No event matches the filters',
 pal_title:'Quick actions', pal_ph:'Type a page, tunnel or action…', pal_none:'Nothing matches', pal_go:'Go to', pal_tunnel:'Tunnel', pal_theme:'Switch light / dark theme', pal_lang:'Switch language (EN / FA)', pal_wizard:'Setup wizard / pair with a link', pal_diag:'Download diagnostics', pal_speed:'Speed test', pal_keys:'Keyboard shortcuts', pal_logout:'Sign out', pal_hint:'↑ ↓ choose · Enter open · Esc close',
 kb_title:'Keyboard shortcuts', kb_palette:'Open quick actions', kb_help:'Show this list', kb_close:'Close dialogs', kb_goto:'Go to a page (press g, then the letter)',
 kb_o:'Overview', kb_t:'Tunnels', kb_b:'Bridges', kb_h:'History', kb_e:'Events', kb_l:'Logs', kb_d:'Diagnose', kb_s:'Settings', kb_a:'Health',
 sp_run:'Run speed test', sp_clear:'Clear results', sp_running:'Testing…', sp_ttfb:'first byte', sp_none:'No results yet', sp_notrend:'The trend appears after two successful tests', sp_hist:'Recent results', sp_ok:'OK', sp_fail:'Failed', sp_client:'The speed test needs the client side of a tunnel (it uses the SOCKS5 port).', mv_apply:'Apply & verify', mv_hint:'Applies the recommended MTU on both sides, measures speed before and after, and reverts automatically if it got slower.', mv_before:'Measuring speed before…', mv_apply_s:'Applying the new MTU…', mv_after:'Measuring speed after…', mv_revert:'Slower - reverting…', mv_kept:'Kept MTU %s (%s → %s Mbps)', mv_reverted:'Reverted to MTU %s: the new value was not faster (%s → %s Mbps)', mv_err:'Stopped: %s', wz_btn:'Setup wizard / import link', wz_title:'Setup wizard', wz_hint:'Paste the setup link of a tunnel from the other panel (Tunnels > Link). The tunnel is created here with the same name and both panels are paired for it in one step; if the same tunnel already exists here, it is only paired.', wz_check:'Check', wz_create:'Create tunnel', wz_edit:'Edit fields first', wz_name:'Tunnel name (from the link)', wz_pair:'Pair', wz_create_pair:'Create & pair', wz_done_both:'Tunnel created and both panels paired', wz_done_pair:'Both panels are paired for this tunnel', wz_pair_fail:'The tunnel is ready but pairing failed', ex_title:'Export / import configuration', ex_hint:'Export all tunnels and agent settings as one file (needs your password: it contains the keys). Import shows a preview of what would change before anything is applied.', ex_export:'Export', ex_import:'Import…', ex_prev:'Import preview', ex_new:'new', ex_changed:'changed', ex_same:'unchanged', ex_invalid:'invalid', ex_apply:'Apply selected', ex_none:'Nothing to apply', ex_done:'%s of %s applied',

 cpu:'CPU', mem:'Memory', disk:'Disk', load:'Load', uptime:'Uptime', restarts:'Auto-restarts', rss:'RAM', conns:'Connections', rx:'RX', tx:'TX', cavg:'AVG', cpeak:'PEAK', traffic:'Traffic', overall_speed:'live', overall_label:'Overall speed', upload:'Upload', download:'Download', sent:'Sent', received:'Received', conn_stats:'Connection Stats', conn_local:'SOCKS clients', conn_sessions:'tunnel sessions', open_sockets:'open sockets', tun_sessions:'live sessions', tun_payload:'this tunnel only', cores:'cores', net_title:'Network', net_whole:'whole server', net_peak:'Peak', net_avg:'Average', net_boot:'since boot', net_hint:'Total traffic of the network interface of this server - every tunnel, the proxy users and everything else. Per-tunnel traffic is on each tunnel card.', client:'client', server:'server',
 active:'active', inactive:'stopped', failed:'failed', activating:'starting', monitor_down:'The monitor service is not running - metrics and history are unavailable.', journal_err:'Cannot read the core logs:', nocore:'no core data', nocore_hint:'The service is running but the core is not reporting stats yet. If this persists, the core may be an older build - run Update. Handshake, traffic and agent data come from these stats.',
 events:'Recent events', none:'Nothing yet', details:'Details', start:'Start', stop:'Stop', restart:'Restart', del:'Delete', edit:'Edit', test:'Link test', key:'Key & link', link:'Setup link',
 create:'Create tunnel', import:'Import link', cancel:'Cancel', delete_btn:'Delete', deleted:'Deleted', save:'Save', close:'Close', confirm_del:'Delete tunnel "%s"? Its service and config are removed.',
 f_name:'Tunnel name', f_transport:'Transport', h_transport:'spoof = UDP+ICMP forged source · tcp = standard non-spoofed TCP', f_real:'Real IP', f_spoof:'Spoofed IP', f_pool:'Spoofed IP pool (comma-separated, optional)', f_peerpool:'Peer spoofed IP pool (optional)',
 h_peerpool:'Every pool address the peer may use, otherwise its packets are dropped (allowed_peers).', f_iface:'Interface', f_port:'Data port', f_icmp:'ICMP ID (0-65535 or 0x..)',
 f_socks:'SOCKS5 port', socks_edit:'Change SOCKS5 port', socks_hint:'The local SOCKS5 proxy port apps connect to (127.0.0.1). Saving restarts this tunnel, so active connections drop for a moment.', f_tun:'Tunnel count', f_mtu:'MTU', f_cwnd:'Initial CWND', f_retries:'Max retries', h_retries:'retransmits before giving up (1-100)', f_rto:'Min RTO (ms)', h_rto:'retransmit-timeout floor; raise on lossy/high-latency links (10-60000)', f_key:'Pre-shared key (blank = generate)', gen:'Generate', server:'server', client:'client',
 auto:'auto-detect', saved:'Saved', created:'Tunnel created', link_hint:'Paste this link in the other panel: Tunnels > Setup wizard. It creates the tunnel there with the same name and pairs both panels (its pairing code is valid for 7 days). It contains the key: keep it private.', fp:'Fingerprint', show:'Show',
 paste_link:'Paste a shadowsplit:// link', apply:'Apply', pw_confirm:'Enter the panel password to reveal the key', reveal:'Reveal',
 level:'Level', search:'Search', lines:'Lines', auto_refresh:'Auto-refresh', run:'Run check', host:'Host', port:'Port', running:'Running...', avg:'Average', handshake_ok:'handshakes OK',
 wd:'Restart all tunnels periodically (global)', wd_hint:'Restarts every tunnel on this server together, on a timer. For one tunnel on its own schedule use Tunnels > Edit > Scheduled restart. Crash recovery works independently of both.', chg_pw:'Change password', old_pw:'Current password', new_pw:'New password (10+ chars)',
 peer_cfg:'Peer server (auto-sync)', peer_hint:'Pair the two panels with the same shared token. Tunnel edits are then pushed to the peer automatically. Use HTTPS between panels.', peer_url:'Peer panel URL', peer_token:'Shared token', peer_token_ph:'paste the token from the other panel', peer_pair:'Pair', peer_gen:'Generate token', peer_check:'Check peer', peer_unpair:'Unpair', peer_paired:'Paired', peer_token_hint:'Copy this token to the OTHER panel (Settings > Peer), then set each panel\u2019s Peer URL.', peer_token_reused:'This panel already has a shared token — reused it so existing paired tunnels keep working. Copy and paste this token into the other panel.', ps_show_tok:'Show token', peer_gen_inline:'Generate', panel_cfg:'Web panel address', panel_cfg_hint:'Changing the port/address restarts the panel — you will reconnect on the new address.', panel_bind:'Bind address', panel_port:'Port', panel_save:'Save & restart panel', panel_warn:'Change the panel address and restart now? You will need to reconnect.', panel_disable:'Disable panel', panel_dis_warn:'Stop the web panel and turn off autostart? This session will end; re-enable it with: shadowsplit panel enable', panel_disabled:'panel is being disabled…',
 act_start_ok:'Started %s', act_stop_ok:'Stopped %s', act_restart_ok:'Restarted %s', working:'Working…',
 adv_tuning:'Advanced tuning & reliability', adv_tuning_sub:'MTU, CWND, retries, RTO, reorder tolerance, restart timers',
 up_direct_desc:'Forged-source UDP/ICMP straight to the server.', up_split_desc:'Send uplink through a manual local SOCKS5 proxy (e.g. Xray).', up_bridge:'Connect via Bridge', up_bridge_desc:'Import WireGuard or OpenVPN — auto-creates & verifies local SOCKS5 uplink.',
 br_title:'Integrated Bridge', br_connect:'Connect via Bridge', br_disconnect:'Disconnect bridge', br_switch:'Change bridge', br_manage:'Bridge', br_none:'No integrated bridges yet.', br_cta_title:'Need a reliable uplink path?', br_cta_hint:'Import a WireGuard (.conf) or OpenVPN (.ovpn) config right here — Shadow Split runs it in an isolated network namespace, verifies real traffic forwarding, and binds it to this tunnel automatically.',
 br_tab_new:'Import WG / OpenVPN', br_tab_exist:'Use existing bridge', br_name:'Bridge name (optional)', br_name_ph:'auto (e.g. br-main)', br_cfg_lbl:'WireGuard (.conf) or OpenVPN (.ovpn) configuration', br_cfg_ph:'Paste [Interface] ... or OpenVPN client profile here, or load a file above', br_load_file:'Load .conf / .ovpn file', br_detected:'Detected', br_user:'OpenVPN username (if required)', br_pass:'OpenVPN password (if required)', br_go:'Connect & verify', br_connecting:'Starting isolated VPN & verifying SOCKS5…', br_connected:'Bridge verified and bound to tunnel', br_connected_warn:'Bridge bound to tunnel (verification still connecting — check details)', br_unlinked:'Bridge disconnected; tunnel switched back to direct mode', br_verify:'Verify now', br_verifying:'Verifying…', br_restart:'Restart bridge', br_delete:'Delete bridge', br_del_ask:'Delete bridge "%s"? Any bound tunnel will switch back to direct mode.',
 br_st_healthy:'Healthy', br_st_connecting:'Connecting', br_st_starting:'Starting', br_st_degraded:'Degraded', br_st_recovering:'Recovering', br_st_down:'Down', br_st_stopped:'Stopped', br_st_error:'Error',
 br_endpoint:'Remote endpoint', br_local:'Internal SOCKS5', br_bound:'Bound tunnels', br_no_exist:'No saved bridges yet — switch to Import to add a WireGuard or OpenVPN config.', br_pick:'Choose bridge', br_disc_stop:'Also stop the bridge if no other tunnel uses it',
 bridges:'Bridges', br_page_sub:'Manage WireGuard & OpenVPN bridges, multi-bridge load balancer, live traffic usage, and health checks.',
 br_add:'Add bridge', br_test_all:'Test all', br_options:'Options', br_bind_tun:'Bind tunnel', br_start:'Start', br_stop:'Stop',
 br_kpi_active:'Healthy bridges', br_kpi_usage:'Total usage', br_kpi_conns:'Active connections', br_kpi_lb:'Load balancer',
 br_total_conns:'total sessions', br_fails:'failures', br_share:'Traffic share', br_usage:'Traffic & usage', br_pool_in:'In LB pool', br_pool_out:'Excluded from LB',
 br_lb_title:'Bridge Load Balancer', br_lb_hint:'Distribute or fail over traffic across multiple healthy bridges through one local SOCKS5 endpoint.',
 br_lb_enable:'Enable load balancer', br_lb_mode:'Balancing strategy', br_lb_port:'Local SOCKS5 port',
 br_lb_m_failover:'Failover (by priority)', br_lb_m_latency:'Lowest Ping (Latency)', br_lb_m_fastest:'Best Speed & Lowest Ping (Smart)', br_lb_m_rr:'Round-Robin', br_lb_m_lc:'Least Connections', br_lb_m_weighted:'Weighted', br_lb_m_aggregate:'Bandwidth Aggregate',
 br_lb_sticky:'Sticky sessions (same client → same bridge)', br_lb_kill:'Drop active connections when a bridge goes down',
 br_lb_adv:'Failover & timeout tuning', br_lb_attempts:'Failover attempts (1–8)', br_lb_dial:'Dial timeout (ms)', br_lb_total:'Total budget (ms)',
 br_lb_save:'Save & apply', br_lb_verify:'Verify LB', br_lb_bind:'Bind tunnel to LB', br_lb_pool_opt:'Load Balancer Pool (auto failover / balance)',
 br_opt_title:'Bridge options', br_opt_weight:'Weight (1–100)', br_opt_prio:'Priority (1–100, lower = preferred)', br_opt_inlb:'Include in load balancer pool', br_opt_mtu:'MTU (0 = auto)', br_opt_port:'Local SOCKS5 port', br_opt_probes:'Health probe targets (host:port per line)',
 br_bind_title:'Bind tunnel to bridge', br_bind_pick:'Client tunnel', br_bind_none:'No client spoof tunnels available to bind.', br_bind_go:'Bind & restart tunnel',
 br_empty_title:'No bridges configured yet', br_empty_hint:'Import one or more WireGuard (.conf) or OpenVPN (.ovpn) profiles to expose isolated local SOCKS5 proxies and combine them with the Load Balancer.',
 br_tab_configs:'VPN Configs', br_tab_lb:'Load Balancer', br_tab_mon:'Monitoring & Usage',
 br_import_multi:'Import VPNs', br_import_sub:'Load multiple WireGuard (.conf) or OpenVPN (.ovpn) files at once, or paste configs below.',
 br_pick_files:'Choose .conf / .ovpn files (multi)', br_paste_add:'Add pasted config', br_queue:'Queued configs', br_queue_empty:'Select one or more .conf / .ovpn files above, or paste a config and click Add.',
 br_add_all_lb:'Add all imported configs to Load Balancer pool', br_auto_en_lb:'Enable Load Balancer automatically', br_auto_bind:'Connect client tunnel (optional)', br_auto_bind_none:'Do not connect yet',
 br_import_go:'Import %s config(s)', br_imported_ok:'Imported %s bridge(s)', br_shared_auth:'OpenVPN credentials (applied to OpenVPN configs)',
 br_flow_in:'Client Tunnels', br_flow_lb:'Load Balancer', br_flow_out:'Active Pool', br_flow_no_tun:'No tunnel connected', br_flow_no_pool:'No configs in pool',
 br_lb_tunnels:'Connected Tunnels', br_lb_tunnels_hint:'Toggle which client tunnels send their uplink through this Load Balancer.', br_lb_members:'Pool Members', br_lb_members_hint:'Toggle which VPN configs participate in balancing/failover.',
 br_lb_desc_failover:'Uses the highest-priority (lowest P#) healthy bridge; switches automatically if it fails.',
 br_lb_desc_latency:'Routes every connection to the healthy bridge with the lowest live ping (ms), failing over automatically to the next-lowest ping.',
 br_lb_desc_fastest:'Smart hybrid: scores each healthy bridge by live ping + available speed/load headroom so traffic always takes the fastest, lowest-latency path.',
 br_lb_desc_rr:'Distributes each new connection evenly across all healthy bridges in turn.',
 disconnected:'disconnected', tb_pend:'pending', clear_proxy_pass:'Clear saved password (no auth)', h_uppass_opt:'Optional — leave empty if the SOCKS5 proxy has no password.',
 br_tab_tun:'Another tunnel', br_tun_pick:'Choose another tunnel on this panel as SOCKS5 uplink', br_tun_none:'No other client tunnels with a SOCKS5 port on this panel.',
 br_tun_card:'Panel tunnels (reusable as uplink)', br_tun_use:'Use as uplink', br_tun_lbl:'Tunnel',
 tun_test_card:'Tunnel test & speedtest', tun_link_test:'Test link', tun_quick_proxy:'Quick fill from another tunnel:',
 upd_cancel:'Stop update', upd_cancel_ask:'Stop the running update? This terminates the build process immediately.', upd_cancelled:'Update stopped',
 br_tab_direct:'Direct spoof', br_tab_manual:'Manual SOCKS5', up_path_title:'Uplink path',
 br_direct_hint:'Send packets directly with spoofed source IP (no proxy or bridge). Any bound bridge will be disconnected.', br_direct_go:'Switch to Direct',
 br_manual_hint:'Route uplink over TCP through a custom SOCKS5 proxy (e.g. Xray/V2Ray or another local proxy). Leave user & password empty if the proxy has no auth.', br_manual_go:'Save SOCKS5 uplink',
 br_switched_direct:'Switched to Direct spoof mode', br_switched_manual:'Switched to Manual SOCKS5 uplink',
 br_lb_desc_lc:'Routes new connections to the healthy bridge with the fewest active sessions.',
 br_lb_desc_weighted:'Distributes connections proportionally according to each bridge’s Weight (W).',
 br_lb_desc_aggregate:'Spreads load across all healthy bridges based on live bandwidth-to-weight ratio.',
 br_uplink_strip:'Uplink Path', br_uplink_change:'Change path', br_uplink_direct:'Direct Spoof (default)', br_uplink_manual:'Manual SOCKS5', br_manage_all:'Manage Bridges',
 br_err_refused:'Local SOCKS5 port is not listening yet (start the bridge service on Linux).', br_col_cfg:'Config', br_col_status:'Status', br_col_checks:'Checks', br_col_dl:'Download', br_col_ul:'Upload', br_col_route:'Routing', br_avg_rtt:'Avg latency', br_in_lb_short:'In LB', br_test_short:'Test', br_edit_short:'Edit',
 lang:'Language', copied:'Copied', copy_failed:'Could not copy automatically - select the text and press Ctrl/Cmd+C', peer_pulls:'pulls through its tunnel', copy:'Copy', not_listening:'SOCKS5 not listening', last_est:'Last handshake', ago:'ago', never:'never', build:'Build', role:'Role',
 note_key:'The pre-shared key authenticates every packet (HMAC). Both sides must use the identical key.', srv_test_hint:'Listens for client packets for 10 s. Press Run here, then run the test on the client at the same time.', no_tunnels:'No tunnels yet.', warnings:'Warnings', upl_used_total:'Proxy used (total)', upl_used_today:'Proxy used today', upl_used_month:'Proxy used this month', upl_used_hint:'Bytes sent through the proxy (uplink frames); the proxy\u2019s own TCP/protocol overhead is not counted, so its real usage is a little higher.', ps_pulled:'Connected: the other panel pulls through its tunnel', upd_route:'Update network', upd_route_hint:'Where updates are downloaded from. By default through this node\u2019s own tunnel when it is up; if not, through the SOCKS5 proxy below; if neither works, directly.', upd_via_tunnel:'Use the local tunnel first', upd_proxy:'SOCKS5 proxy (user:password@host:port, optional)', upd_via:'via', rv_title:'Reverse SOCKS5 test', rv_listen:'Proxy on this server', rv_target:'Destination on the Iran side (host:port)', rv_test:'Test', rv_testing:'Testing…', rv_ok:'Data came back through the tunnel', rv_hint:'Walks the same path your program uses: the local proxy, the Iran side\'s verdict (its Allowed destinations list, then the connection) and the bytes that come back. The destination must be listed on the Iran side.', rvs_proxy:'Local proxy answered', rvs_verdict:'Iran side accepted and connected', rvs_data:'Data came back', rve_proxy_down:'Nothing listens on the reverse proxy address - save the setting and restart the tunnel', rve_auth:'The proxy rejected the user / password', rve_denied:'Iran refused: the destination is not in its Allowed destinations', rve_refused:'Iran could not connect: nothing listens on that port there', rve_unreachable:'No verdict from the Iran side: the tunnel is down, the name does not resolve there, or the Iran side is not updated / has an empty allowlist', rve_general:'The Iran side reported an error', rve_no_data:'Connected, but the service sent nothing back (it may need TLS or another protocol)', upd_tok:'GitHub token (private repository)', upd_tok_hint:'A personal access token with read access to the repository; a fine-grained token with only Contents: read is enough. It is stored on this server only (0600), never shown again and never put in a command line. Leave empty to keep the saved one.', upd_tok_del:'Remove the saved token', upd_tok_del_ask:'Remove the saved GitHub token? Updates from a private repository fail until you set one again.',
 sec_uplink:'Uplink (this side → server)', f_uplink:'Uplink path', h_uplink:'Direct spoof = forged-source packets, as before. Via SOCKS5 proxy = everything this side sends goes over TCP through a local proxy; the server still answers with spoofed packets, so the proxy only carries the small uplink.', up_direct:'Direct spoof', up_split:'Via SOCKS5 proxy', f_upsport:'Server uplink port', h_upsport:'The TCP port the server listens on for uplinks (Accept uplink over TCP). Default 8443; it must be open on the server.', f_upproxy:'Proxy host:port', h_upproxy:'For example 127.0.0.1:10808 (Xray). Empty = plain TCP without a proxy.', f_upuser:'Proxy user (optional)', f_uppass:'Proxy password (optional)', h_uppass:'Never shown again. Leave empty to keep the saved one.', f_upconns:'Uplink connections (1-4)', f_upack:'ACK folding (1-8)', h_upack:'1 = off. Higher values save proxy quota but slow down how fast the download speeds up.', sec_uplink_srv:'Uplink listener', f_uplisten:'Accept uplink over TCP', up_off:'Off', up_on:'On', f_upport:'Uplink TCP port', h_upport:'Open this TCP port in the server firewall / provider panel. It must equal the client\'s port (synced automatically).', upl_title:'Uplink via proxy', upl_state:'State', upl_up:'connected', upl_down:'disconnected', upl_rtt:'Uplink round trip', upl_reconn:'Reconnects', upl_share:'Proxy share of download', upl_mult:'Quota saving', upl_test:'Test uplink', upl_testing:'Testing…', upl_ok:'The uplink works', upl_srv:'Uplink listener', upl_clients:'Open uplinks', upl_fails:'Failed handshakes', upl_port:'Port', upl_fw:'Open this TCP port in the firewall / provider panel.', ust_proxy_reachable:'Proxy reachable', ust_proxy_connect:'Connected to the server', ust_handshake:'Handshake (key accepted)', ust_keepalive:'Round trip', ue_proxy_unreachable:'Proxy unreachable - start Xray/V2Ray or fix the proxy address', ue_proxy_timeout:'No answer in time - the proxy or the server is not responding', ue_proxy_auth:'The proxy rejected the user/password', ue_proxy_rejected:'The proxy refused to connect to the server', ue_server_port_closed:'The server\'s uplink port is closed - enable \'Accept uplink over TCP\' on the server and open the port in its firewall', ue_proxy_protocol:'The address is not a SOCKS5 proxy', ue_handshake_failed:'Handshake failed - the pre_shared_key differs, or this is not a Shadow Split uplink port', ue_handshake_timeout:'Handshake timed out', ue_io:'Network error', hc_no_core:'The installed core has no split uplink', hh_no_core:'Run Update so the core supports uplink_mode=split', hc_proxy_ok:'Uplink proxy {proxy} is reachable', hc_proxy_down:'Uplink proxy {proxy} is not reachable', hh_proxy_down:'Start the proxy (Xray/V2Ray) or fix the address in the tunnel\'s uplink settings', hc_no_stats:'No uplink statistics yet', hh_no_stats:'Wait a few seconds after (re)starting the tunnel, then use Test uplink', hc_conns:'Uplink connections up: {up} of {want}', hh_conns:'Use Test uplink to see which step fails (proxy, server port or key)', hc_no_downlink:'No spoofed downlink packets have arrived', hh_no_downlink:'The server\'s forged packets do not reach this host: check rp_filter (net.ipv4.conf.all.rp_filter=0) and whether the provider drops inbound spoofed traffic', hc_downlink_ok:'Spoofed downlink packets are arriving', hc_rtt:'Uplink round trip {ms} ms through the proxy', hc_share:'The proxy carries {pct}% of the downloaded bytes', hc_flaps:'The uplink reconnected {n} times', hh_flaps:'The proxy or the path to the server is unstable', hc_listen_ok:'Uplink listener is up on TCP {port}', hc_listen_down:'Nothing listens on TCP {port}', hh_listen_down:'Restart the tunnel and check that the port is free', hc_fw:'Open TCP {port} in the firewall / provider panel', hh_fw:'Split clients connect to this port through their proxy', hc_srv_conns:'Uplink connections open: {n}', hh_srv_conns:'No split client is connected right now', hc_auth_failed:'{n} uplink handshakes failed', hh_auth_failed:'A client with the wrong pre_shared_key, or a scanner, is knocking on the port', hc_mm_listen:'Split uplink is on here but the server does not listen for it', hh_mm_listen:'On the server turn on \'Accept uplink over TCP\', or save this tunnel again to sync it', hc_mm_port:'Uplink port differs: here {here}, server {there}', hh_mm_port:'Set the same uplink port on both sides', hc_mm_key:'pre_shared_key differs from the server\'s (the uplink handshake will fail)', hh_mm_key:'Copy the key from one panel to the other'
},
/* Persian strings (RTL) */
fa: {
 ev_tab:'رویدادها', upd_failed:'آپدیت ناموفق بود - لاگ را ببین', ui_title:'ظاهر و رابط کاربری', ui_shine:'براقی (گرادیان سفید روی باکس‌ها)', ui_shine_amt:'شدت براقی', ui_hint:'تنظیمات ظاهری فقط برای همین مرورگر (به‌صورت محلی ذخیره می‌شود). تغییرات فوراً اعمال می‌شود.', ui_theme:'تم', ui_pal:'پالت رنگ', ui_blur:'بلور منو و هدر', ui_cblur:'بلور باکس‌ها (کارت‌ها)', ui_glass:'شفافیت شیشه', ui_bg:'شدت رنگ بک‌گراند', ui_radius:'گردی گوشه‌ها', ui_speed:'سرعت حرکت بک‌گراند', ui_anim:'بک‌گراند متحرک', ui_grid:'نمایش شبکه', ui_compact:'کارت‌های فشرده', ui_reset:'بازگشت به پیش‌فرض', th_dark:'تیره', th_light:'روشن', th_auto:'خودکار (سیستم)', pal_default:'آبی', pal_pink:'صورتی / بنفش', pal_ocean:'اقیانوسی', pal_emerald:'زمردی', pal_sunset:'غروب', pal_mono:'تک‌رنگ', sp_slow:'آهسته', sp_norm:'معمولی', sp_fast:'سریع', remember:'مرا در این دستگاه وارد نگه دار (۳۰ روز)', sec_general:'عمومی', sec_addr:'آدرس‌ها', sec_port:'پورت و اینترفیس', sec_perf:'کارایی', sec_rel:'پایداری و ری‌استارت', sec_sec:'امنیت', f_autorestart:'ری‌استارت خودکار', h_autorestart:'اگر پروسهٔ تونل بسته شد systemd چه کند', f_lossdec:'پنجره‌ی باقی‌مانده بعد از fast retransmit (٪)', h_lossdec:'۵۰ = پیش‌فرض (با هر گم‌شدن پنجره نصف می‌شود). ۶۰ تا ۸۰ روی خط‌های پرنویزی که بدون ازدحام بسته گم می‌کنند سرعت بیشتری نگه می‌دارد؛ timeout نرم نمی‌شود. به هسته‌ای نیاز دارد که پشتیبانی کند (هسته‌های قدیمی نادیده‌اش می‌گیرند). روی سمتِ فرستنده‌ی ترافیک مهم تنظیم کن (برای دانلود، سرور).', f_periodic:'ری‌استارت زمان‌بندی‌شده هر (ساعت)', h_periodic:'۰ = خاموش. مثلاً ۶ یعنی این تونل هر ۶ ساعت ری‌استارت می‌شود؛ بدون توجه به این مقدار، هر وقت خراب شود هم ری‌استارت می‌شود.', ar_fail:'هنگام خطا (پیش‌فرض)', ar_always:'همیشه', ar_no:'هرگز', f_restartsec:'تأخیر ری‌استارت (ثانیه)', link_check:'در حال بررسی ارتباط…', link_ok:'ارتباط برقرار', link_down:'طرف مقابل در دسترس نیست', pending:'در انتظار اتصال', pending_hint:'سرویس روشن است ولی از وقتی بالا آمده هیچ اتصالی از این تونل رد نشده: تونل با اولین اتصال SOCKS5 وصل می‌شود. برای بررسی، سمت کلاینت «تست» را بزن.', host_ping:'پینگ هاست', host_ping_hint:'پینگ (ICMP) به خودِ هاست مقابل: یعنی هاست در دسترس است، نه اینکه تونل وصل باشد.', link_host_only:'هاست طرف مقابل بالاست، تانل برقرار نیست', hs:'هندشیک', no_hs:'هنوز هندشیکی نشده', peer_panel:'پنل مقابل', via_tunnel:'از طریق تانل', via_proxy:'از طریق پروکسی', theme:'تم', upd_title:'آپدیت', upd_hint:'از آخرین نسخه دوباره build می‌کند و سرویس‌ها را ری‌استارت می‌کند. تونل‌ها، کلیدها و کانفیگ حفظ می‌شود (قبلش بکاپ گرفته می‌شود).', upd_cur:'فعلی', upd_new:'آخرین', upd_now:'آپدیت کن', upd_check:'بررسی آپدیت', upd_running:'در حال آپدیت…', upd_avail:'آپدیت موجود است', upd_latest:'نسخه شما به‌روز است', upd_warn:'آپدیت همین حالا شروع شود؟ پنل وسط آپدیت ری‌استارت می‌شود و باید دوباره وارد شوی.', upd_started:'آپدیت شروع شد', upd_reconnect:'پنل در حال ری‌استارت است… اتصال مجدد', panel_ver:'نسخهٔ پنل', core_commit:'کامیت هسته', upd_built:'ساخته‌شده', ver_stale:'build-info نسخهٔ %s را نشان می‌دهد - احتمالاً پروسهٔ پنل بعد از آخرین آپدیت ری‌استارت نشده؛ از نوار بالا «ری‌استارت پنل» را بزن.', overview:'نمای کلی', tunnels:'تونل‌ها', logs:'لاگ‌ها', health:'سلامت', diagnose:'عیب‌یابی', settings:'تنظیمات', login:'ورود', password:'رمز عبور', logout:'خروج',
 restart_panel:'ری‌استارت پنل', restart_core:'ری‌استارت Core', restart_panel_warn:'وب‌پنل همین حالا ری‌استارت شود؟ چند ثانیه قطع می‌شوی.', restart_core_warn:'همهٔ تونل‌ها همین حالا ری‌استارت شوند؟ اتصال‌های فعال روی همهٔ تونل‌ها لحظه‌ای قطع می‌شود.', restart_core_ok:'همهٔ تونل‌ها ری‌استارت شدند', restart_core_part:'ری‌استارت بعضی تونل‌ها ناموفق بود - Diagnose را ببین',
 ps_title:'پنل‌های جفت‌شده', ps_hint:'ساده‌ترین راه: در پنل مقابل روی یک تونل «لینک» را بزن و اینجا با «جفت‌کردن با لینک» (یا تونل‌ها ← ویزارد راه‌اندازی) بچسبان: اگر لازم باشد تونل با همان نام ساخته می‌شود و دو پنل جفت می‌شوند. تونل‌های یک پنل یک توکن مشترک دارند؛ ویرایش‌ها و تنظیمات ایجنت فقط به پنلِ همان تونل می‌رود. جفت‌کردن دستی برای موارد خاص است.', ps_link_pair:'جفت‌کردن با لینک', ps_pair:'جفت‌کردن تونل‌ها', ps_none:'هنوز هیچ تونلی جفت نشده است.', ps_unpaired:'جفت‌نشده', ps_test:'تست', ps_test_all:'تست پنل', ps_unpair_all:'قطع همه', ps_reach:'در دسترس', ps_unreach:'در دسترس نیست', ps_token_bad:'توکن رد شد', ps_unknown:'هنوز بررسی نشده', ps_last:'آخرین سینک', ps_never:'هرگز', ps_ago:'%s پیش', ps_cfg:'کانفیگ', ps_agent:'ایجنت', ps_synced:'سینک‌شده', ps_failed:'ناموفق', sec_rev_srv:'SOCKS5 معکوس (این سرور ← ایران)', f_revlisten:'آدرس شنود SOCKS5', h_revlisten:'خالی = خاموش. مثلاً 127.0.0.1:1081. برنامه‌های روی این سرور (بات تلگرام، curl) از آن به‌عنوان پروکسی SOCKS5 استفاده می‌کنند؛ هر اتصال از تونل می‌گذرد و از سمت ایران وصل می‌شود و ایران فقط مقصدهای لیست مجاز را وصل می‌کند.', f_revuser:'نام کاربری پروکسی (اختیاری)', f_revpass:'رمز پروکسی (اختیاری)', f_revpublic:'اجازه‌ی آدرس غیرمحلی', h_revpublic:'خاموش یعنی فقط loopback. روشن‌کردنش نام کاربری و رمز می‌خواهد، وگرنه هر کس به پورت برسد می‌تواند به سمت ایران اتصال باز کند.', sec_rev_cli:'SOCKS5 معکوس (سمت ایران)', f_revallow:'مقصدهای مجاز', h_revallow:'سمت ایران وقتی این سرور بخواهد به چه چیزی وصل شود. * بنویس تا هر مقصد عمومی مجاز شود: مثل یک خروجی در ایران برای باز کردن سایت‌های ایرانی، ولی هیچ‌وقت به شبکه‌ی خود ایران (127.0.0.1، 10.x، 192.168.x ...) نمی‌رسد. یا موارد دقیق host:port را با کاما یا خط جدا بنویس (این‌ها می‌توانند محلی باشند، مثل 127.0.0.1:8000)؛ *:443 و site.example:* هم کار می‌کنند. خالی = قابلیت خاموش.', bk_local:'نسخه‌های پشتیبان محلی', bk_local_hint:'خط فرمان و بکاپ خودکارِ قبل از آپدیت یا بازیابی، نسخه‌های .tar.gz را در پوشه زیر می‌نویسند. برای اینکه هیچ نسخه‌ای روی این سرور نماند این را خاموش کن: بکاپ را از همین‌جا دانلود کن یا بات تلگرام بفرستد.', bk_local_on:'نگه‌داشتن نسخه‌های پشتیبان روی این سرور', bk_keep:'جدیدترین‌ها را نگه دار', bk_files:'نسخه‌ها', bk_extra:'بیش از حد مجاز نسخه روی دیسک است: با دکمه زیر پاک کن یا بزن: shadowsplit backup --prune', bk_prune:'پاک‌کردن نسخه‌های قدیمی', bk_prune_ask:'نسخه‌های قدیمی پاک شوند؟ تا وقتی ذخیره محلی روشن است جدیدترین‌ها می‌مانند؛ با خاموش بودن همه پاک می‌شوند.', ps_pulled_note:'طبیعی است: این پنل مستقیم به آن یکی نمی‌رسد؛ تغییرها وقتی می‌رسند که آن پنل از طریق تونلش آن‌ها را بگیرد.', ps_queued:'در صف - پنل مقابل از طریق تونلش می‌گیرد', ps_conflict:'تداخل', ps_unp:'جفت‌نشده', ps_remote_missing:'پنل مقابل تونل جفت‌شده‌ای با این نام ندارد (نام باید در هر دو پنل یکی باشد)', ps_remote_has:'آن‌طرف دارد', ps_remote_ok:'از دو طرف جفت شده', ps_link:'لینک راه‌اندازی تونل (اختیاری)', ps_link_hint:'لینک راه‌اندازی این تونل را بچسبان تا تونل و آدرس طرف مقابل پر شود (پورت پنل را چک کن). لینک فقط در مرورگر خوانده می‌شود و ارسال نمی‌شود.', ps_pick:'تونل‌های مورد جفت‌شدن', ps_reuse:'این پنل قبلاً جفت شده: توکن و پراکسی‌اش دوباره استفاده می‌شود.', ps_need_tunnel:'حداقل یک تونل انتخاب کن.', ps_confirm_unpair:'جفتِ %s قطع شود؟', ps_confirm_all:'جفتِ همهٔ تونل‌ها با این پنل قطع شود؟', ps_via:'مسیر', ps_direct:'مستقیم', ps_gen_hint:'ساخت توکن جدید (بعد آن را برای همین تونل‌ها در پنل مقابل وارد کن)', ps_busy:'در حال بررسی…', ps_peer_has:'در پنل مقابل:',
 c_reordering:'جابه‌جایی بسته‌ها', c_icmp_throttle:'محدودیت ICMP', c_kept:'حفظ شد', f_reorder:'تحمل جابه‌جایی بسته (ms)', h_reorder:'مدتی که یک شکاف در توالی بسته‌ها باید دوام بیاورد تا «گم‌شدن» حساب شود. 0 = فوری (پیش‌فرض). فقط برای مسیرهایی که بسته‌ها را جابه‌جا می‌کنند مفید است و بازیابی گم‌شدن واقعی را کمی کند می‌کند. ایجنت هوشمند می‌تواند خودش تنظیمش کند.', ag_reorder:'بسته‌های تکراری', ag_absorbed:'جذب‌شده',
 tab_telegram:'تلگرام', tg_title:'بات تلگرام', tg_hint:'این پنل (و پنل‌های جفت‌شده با آن) را از تلگرام کنترل کن و هشدار بگیر. فقط به chat IDهای لیست زیر جواب داده می‌شود و بقیه بی‌صدا نادیده گرفته می‌شوند. اول به بات /start بفرست، بعد chat ID عددی خودت را اضافه کن (مثلاً از @userinfobot).', tg_enable:'بات روشن', tg_token:'توکن بات', tg_token_ph:'123456:ABC… از @BotFather', tg_token_set:'توکن ذخیره شده (پنهان) - برای تعویض تایپ کن', tg_token_hint:'در یک فایل خصوصی روی همین سرور نگه داشته می‌شود؛ دوباره نمایش داده نمی‌شود و لاگ نمی‌شود. رمزی که با بات ریست شود در تاریخچه‌ی چت تلگرام تو می‌ماند.', tg_proxy:'پراکسی SOCKS5 برای تلگرام', tg_proxy_on:'استفاده از پراکسی', tg_proxy_use:'استفاده از', tg_proxy_fmt:'قالب: host:port (SOCKS5 بدون رمز)، مثلاً %s. پیشنهاد، پورت SOCKS5 خودِ تونل همین پنل است؛ هر SOCKS5 دیگری هم می‌شود.', tg_proxy_nosuggest:'قالب: host:port (SOCKS5 بدون رمز)، مثلاً 127.0.0.1:1080. این سرور پورت SOCKS5 تونل ندارد (فقط سمت کلاینت تونل دارد) پس پیشنهادی نیست: اگر تلگرام مستقیم در دسترس است پراکسی را خاموش بگذار، وگرنه هر SOCKS5 قابل‌دسترس را بنویس.', tg_proxy_hint:'اختیاری: بات را از یک پراکسی SOCKS5 به api.telegram.org وصل کن، برای سرورهایی که تلگرام رویشان بسته است. خاموشش کنی مستقیم وصل می‌شود (آدرس ذخیره می‌ماند).', tg_save:'ذخیره', tg_test:'ارسال پیام آزمایشی', tg_clear_token:'حذف توکن', tg_confirm_clear:'توکن ذخیره‌شده حذف شود؟ بات تا اضافه‌شدن دوباره‌ی توکن متوقف می‌ماند.', tg_admins:'ادمین‌ها', tg_admin_id:'Chat ID', tg_admin_name:'نام (اختیاری)', tg_add:'افزودن ادمین', tg_remove:'حذف', tg_lv_view:'مشاهده', tg_lv_operate:'عملیات', tg_lv_full:'کامل', tg_lv_hint:'مشاهده: فقط خواندن. عملیات: به‌علاوه شروع/توقف/ری‌استارت تونل و روشن/خاموش/ریست ایجنت. کامل: به‌علاوه ری‌استارت هسته/پنل و ریست رمز.', tg_status_ok:'متصل به @%s', tg_status_bad:'متصل نیست: %s', tg_status_none:'هنوز بررسی نشده', tg_listen_off:'به دستورها گوش نمی‌دهد: «بات روشن» را فعال کن، یک ادمین و توکن اضافه کن و ذخیره را بزن', tg_listen_ok:'به دستورها گوش می‌دهد (آخرین بررسی %s ثانیه پیش)', tg_listen_bad:'دستورها دریافت نمی‌شود: %s', tg_listen_wait:'در حال شروع گوش‌دادن…', tg_test_off:'پیام آزمایشی فرستاده شد ولی بات هنوز گوش نمی‌دهد: «بات روشن» را فعال کن و ذخیره را بزن', tg_unsaved:'تغییرات ذخیره‌نشده داری - ذخیره را بزن', tg_route:'مسیر استفاده‌شده', tg_admin_dup:'این chat ID از قبل ادمین است', tg_audit:'لاگ عملیات', tg_audit_empty:'هنوز چیزی نیست', tg_test_ok:'پیام آزمایشی برای %s ادمین فرستاده شد', tg_alerts_hint:'اعلان‌ها برای همه‌ی ادمین‌ها می‌رود. نوع‌هایی که نمی‌خواهی را خاموش کن؛ بات (ادمین ← اعلان‌ها) همین کلیدها را دارد.', bk_title:'بکاپ', bk_hint:'تنظیمات (تونل‌ها با کلیدهایشان و تنظیمات پنل) را به‌صورت یک فایل دانلود کن - چون کلید دارد رمز پنل لازم است. خصوصی نگهش دار. یک نسخه‌ی روزانه را هم می‌شود در تلگرام گرفت (تنظیمات ← تلگرام).', bk_dl:'دانلود بکاپ', tg_backup:'بکاپ روزانه', tg_backup_on:'هر روز بفرست', tg_backup_hint:'تنظیمات (تونل‌ها، کلیدها، تنظیمات پنل) را روزی یک‌بار به‌صورت فایل در تلگرام برای ادمین‌های سطح کامل می‌فرستد. هیچ چیزی روی این سرور نگه داشته نمی‌شود، پس دیسک را پر نمی‌کند. فایل کلید دارد: خصوصی نگهش دار.', tg_backup_now:'ارسال بکاپ همین حالا', tg_backup_last:'آخرین ارسال', tg_backup_never:'هنوز فرستاده نشده', tg_backup_ok:'بکاپ برای %s ادمین فرستاده شد', tg_notif:'اعلان‌ها', tg_notif_on:'اعلان‌ها روشن', tg_al_down:'قطع و وصل تونل', tg_al_errors:'خطاها و جواب‌ندادن طرف مقابل', tg_al_agent:'حلقه‌ی ری‌استارت و برگشت ایجنت', tg_al_update:'نتیجه‌ی آپدیت', tg_al_peer:'در دسترس نبودن پنل مقابل', tg_traffic:'گزارش مصرف ترافیک', tg_tr_off:'خاموش', tg_tr_daily:'روزانه', tg_tr_weekly:'هفتگی', tg_traffic_hint:'مصرف آپلود و دانلود هر تونل از گزارش قبلی تا الان را می‌فرستد. هر وقت خواستی در بات با /traffic هم می‌بینی.',
 history:'تاریخچه', up24:'آپ‌تایم ۲۴ ساعت', h_up24:'آپ‌تایم ۲۴ ساعت', h_up7:'آپ‌تایم ۷ روز', h_incidents:'حادثه‌ها', h_inc_title:'حادثه‌ها (۷ روز)', h_avail:'دسترس‌پذیری', h_latency:'تأخیر (RTT)', h_retx:'نرخ ارسال مجدد', h_sess:'نشست‌ها', h_traffic:'ترافیک', h_r_1h:'۱ ساعت', h_r_6h:'۶ ساعت', h_r_12h:'۱۲ ساعت', h_r_24h:'۲۴ ساعت', h_r_72h:'۷۲ ساعت', h_r_7d:'۷ روز', h_l_up:'بالا', h_l_down:'قطع', h_l_part:'نیمه', h_l_none:'بدون داده', h_start:'شروع', h_duration:'مدت', h_cause:'علت احتمالی', h_ongoing:'ادامه دارد', h_none:'در ۷ روز اخیر حادثه‌ای نبوده.', h_nodata:'هنوز تاریخچه‌ای ثبت نشده - مانیتور هر دقیقه یک نقطه می‌نویسد.', h_cov:'فقط %s% از این بازه ثبت شده.', hc_service_stopped:'سرویس متوقف بود', hc_restarted:'سرویس ری‌استارت شد', hc_no_handshake:'هندشیک نشد: طرف مقابل در دسترس نیست یا کلید/پورت نمی‌خواند', hc_heavy_loss:'قبلش loss سنگین بود', hc_no_peer_packets:'هیچ بسته‌ای از طرف مقابل نیامد',
 c_now:'اکنون', avg_win:'میانگین بازه', rtt:'تأخیر (RTT)', open_all:'باز کردن', details:'جزئیات', f_addr:'آدرس', side_collapse:'جمع‌کردن منو', tb_up:'بالا', tb_down:'قطع', nav_more:'بیشتر', tab_general:'عمومی', tab_appearance:'ظاهر', tab_panel:'وب‌پنل', tab_peer:'سینک طرف مقابل', tab_security:'امنیت', tab_update:'آپدیت',
 panel_path:'مسیر سفارشی لینک (اختیاری)', panel_path_ph:'برای نداشتن مسیر خالی بگذار', panel_path_hint:'پنل را زیر یک مسیر مخفیِ اضافه سرو کن، مثلاً https://host:port/thispath — پیداکردنش با اسکن سخت‌تر می‌شود. خالی = مثل الان روی ریشه.',
 sync_proxy:'سینک از طریق پراکسی SOCKS5 (اختیاری)', sync_proxy_ph:'مثلاً 127.0.0.1:1080', sync_proxy_hint:'پراکسی SOCKS5 به‌عنوان آخرین راه، فقط برای سینک پنل‌ها (نه ترافیک تونل). پنل‌ها به این ترتیب همدیگر را امتحان می‌کنند: ۱) مستقیم، ۲) از طریق پروکسی SOCKS5 خودِ یک تونل محلی، ۳) از طریق این پراکسی. برای زمانی بگذار که هم اتصال مستقیم و هم تونل‌ها قطع‌اند ولی این مسیر کار می‌کند. خالی = فقط مستقیم و تونل امتحان می‌شوند.',
 clear_events:'پاک کردن', clear_events_confirm:'همهٔ رویدادهای اخیر پاک شوند؟ این کار قابل بازگشت نیست.',
 ag_title:'ایجنت هوشمند', ag_on:'روشن', ag_dir:'اینجا تنظیم می‌کند', ag_up:'آپلود (کلاینت ← سرور)', ag_down:'دانلود (سرور ← کلاینت)', ag_retx:'نرخ ارسال مجدد', ag_retx_hist:'نرخ ارسال مجدد (۳۰ دقیقهٔ اخیر)', ag_jitter:'جیتر', ag_gaveup:'رهاشده', ag_now:'الان', ag_base:'پایه', ag_strategy:'استراتژی', ag_log:'تصمیم‌ها', ag_reset:'برگشت به تنظیمات پایه', ag_reset_confirm:'تنظیماتی که ایجنت از آن شروع کرده برگردد و ایجنت ۳۰ دقیقه متوقف شود؟', ag_need_core:'Core نصب‌شده هنوز نمی‌تواند تنظیمات را زنده اعمال کند - آپدیت بزن تا ایجنت بتواند عمل کند (تا آن موقع فقط مشاهده می‌کند).', ag_saved_synced:'ذخیره شد و با پنل طرف مقابل سینک شد', ag_saved_local:'ذخیره شد (پنل طرف مقابل جفت نشده)', ag_saved_unsynced:'اینجا ذخیره شد، ولی پنل طرف مقابل تأیید نکرد',
 st_balanced:'متعادل', st_reliability:'اولویت پایداری', st_low_latency:'تأخیر کم',
 c_off:'خاموش', c_uplink_stall:'وقفه‌ی مسیر ارسال', c_not_applicable:'لازم نیست (TCP)', c_observe_only:'فقط مشاهده', c_service_down:'سرویس خاموش', c_restart_loop:'حلقهٔ ری‌استارت', c_paused:'متوقف', c_settling:'در حال پایدار شدن', c_no_metrics:'هنوز داده‌ای نیست', c_idle:'بی‌کار', c_peer_unresponsive:'طرف مقابل جواب نمی‌دهد', c_stable:'پایدار', c_jitter:'جیتر', c_packet_loss:'از دست رفتن پکت', c_resource_pressure:'فشار CPU', c_healthy:'سالم', c_verifying:'در حال تأیید', c_applied:'اعمال شد', c_verified:'تأیید شد', c_rollback:'برگشت داده شد', c_manual:'تغییر دستی', c_reset:'ریست', c_settings:'تنظیمات', c_error:'خطا',
 sy_synced:'سینک شد', sy_queued:'در صف (peer می‌گیرد)', sy_failed:'سینک ناموفق', sy_conflict:'تعارض سینک', sy_unpaired:'جفت نشده', sy_pending:'در انتظار سینک',
 cert_title:'سرتیفیکیت SSL اختصاصی', cert_hint:'به‌جای سرتیفیکیت خودامضا، یک سرتیفیکیت واقعی برای دامنه‌ات (مثلاً سرتیفیکیت Let’s Encrypt) استفاده کن تا مرورگرها دیگه هشدار ندن. مسیر فایل‌هایی که از قبل روی همین سرور آپلود کردی رو بده — کپی می‌شن و TLS روشن می‌شه. فایل‌ها باید توسط root قابل خوندن باشن و زیر /root یا /home نباشن (سرویس پنل اجازهٔ خوندن اون دو مسیر رو نداره).', cert_path:'مسیر فایل سرتیفیکیت (.crt / .pem / fullchain)', cert_path_ph:'/etc/letsencrypt/live/yourdomain/fullchain.pem', key_path:'مسیر فایل کلید خصوصی', key_path_ph:'/etc/letsencrypt/live/yourdomain/privkey.pem', cert_apply:'اعمال سرتیفیکیت و ری‌استارت پنل', cert_both_required:'هم مسیر سرتیفیکیت و هم مسیر کلید لازمه.',
 diag_title:'دکتر تونل', diag_hint:'کل مسیر تونل را بررسی می‌کند و تنظیمِ اشتباه را نام می‌برد. برای بررسی دوطرفه، لینکِ راه‌اندازیِ طرف مقابل را بچسبانید (پورت‌ها، ICMP id، کلید و جفت‌شدنِ IP جعلی).', peer_link:'لینک راه‌اندازی طرف مقابل (اختیاری)', run_diag:'اجرای عیب‌یابی', mtu_for:'تست MTU برای:', diag_for:'تانل:', mtu_test:'تست MTU', mtu_path:'MTU مسیر', mtu_rec:'پیشنهادی', mtu_cur:'فعلی', mtu_apply:'اعمال پیشنهادی',
 dg_dl:'دانلود فایل عیب‌یابی', dg_hint:'یک فایل متنی بدون اطلاعات حساس (نسخه‌ها، سلامت، تنظیمات بدون کلید، ۲۰۰ خط آخر لاگ، آمار) برای فرستادن موقع کمک‌خواستن. کلیدها، توکن‌ها و هش رمز حذف می‌شوند.', sp_title:'تست سرعت', sp_hint:'یک فایل را از راه پورت SOCKS5 تونل با چند جریان موازی دانلود می‌کند. فقط وقتی دکمه را بزنی اجرا می‌شود و پهنای باند واقعی مصرف می‌کند.', sp_url:'آدرس فایل تست (خالی = پیش‌فرض)', sp_streams:'جریان موازی', 
 tm_edit:'برچسب، رنگ، یادداشت', tm_title:'برچسب، رنگ و یادداشت', tm_hint:'همه‌جا روی همین تونل نمایش داده می‌شود و با پنل جفت‌شده سینک می‌شود تا دو طرف یکی باشند (ویرایشِ جدیدتر برنده است).', tm_label:'برچسب (کوتاه)', tm_color:'رنگ', tm_note:'یادداشت', tm_none:'بدون رنگ', tm_c_blue:'آبی', tm_c_green:'سبز', tm_c_amber:'کهربایی', tm_c_red:'قرمز', tm_c_purple:'بنفش', tm_c_pink:'صورتی', tm_c_teal:'فیروزه‌ای', tm_synced:'ذخیره شد و برای پنل جفت‌شده فرستاده شد', tm_local:'اینجا ذخیره شد (پنل جفت‌شده جواب نداد)',
 ef_all:'همه‌ی سطح‌ها', ef_error:'خطاها', ef_warn:'هشدارها', ef_info:'اطلاعات', ef_tunnel:'همه‌ی تونل‌ها', ef_search:'جستجو…', ef_csv:'دانلود CSV', ef_count:'%s از %s رویداد', ef_empty:'هیچ رویدادی با فیلترها نمی‌خواند',
 pal_title:'دسترسی سریع', pal_ph:'یک صفحه، تونل یا کار را بنویس…', pal_none:'چیزی پیدا نشد', pal_go:'رفتن به', pal_tunnel:'تونل', pal_theme:'تغییر تم روشن / تیره', pal_lang:'تغییر زبان (EN / FA)', pal_wizard:'ویزارد راه‌اندازی / جفت‌کردن با لینک', pal_diag:'دانلود فایل عیب‌یابی', pal_speed:'تست سرعت', pal_keys:'میانبرهای کیبورد', pal_logout:'خروج', pal_hint:'↑ ↓ انتخاب · Enter باز کردن · Esc بستن',
 kb_title:'میانبرهای کیبورد', kb_palette:'باز کردن دسترسی سریع', kb_help:'نمایش همین فهرست', kb_close:'بستن پنجره‌ها', kb_goto:'رفتن به یک صفحه (g را بزن، بعد حرف)',
 kb_o:'نمای کلی', kb_t:'تونل‌ها', kb_b:'بریج‌ها', kb_h:'تاریخچه', kb_e:'رویدادها', kb_l:'لاگ‌ها', kb_d:'عیب‌یابی', kb_s:'تنظیمات', kb_a:'سلامت',
 sp_run:'اجرای تست سرعت', sp_clear:'پاک‌کردن نتایج', sp_running:'در حال تست…', sp_ttfb:'اولین بایت', sp_none:'هنوز نتیجه‌ای نیست', sp_notrend:'روند بعد از دو تست موفق نمایش داده می‌شود', sp_hist:'نتایج اخیر', sp_ok:'موفق', sp_fail:'ناموفق', sp_client:'تست سرعت سمت کلاینت تونل را می‌خواهد (از پورت SOCKS5 استفاده می‌کند).', mv_apply:'اعمال و راستی‌آزمایی', mv_hint:'MTU پیشنهادی را روی هر دو طرف اعمال می‌کند، سرعت را قبل و بعد می‌سنجد و اگر کندتر شد خودکار برمی‌گرداند.', mv_before:'سنجش سرعت قبل…', mv_apply_s:'اعمال MTU جدید…', mv_after:'سنجش سرعت بعد…', mv_revert:'کندتر شد - در حال برگرداندن…', mv_kept:'MTU %s نگه داشته شد (%s ← %s Mbps)', mv_reverted:'به MTU %s برگشت: مقدار جدید سریع‌تر نبود (%s ← %s Mbps)', mv_err:'متوقف شد: %s', wz_btn:'ویزارد راه‌اندازی / ورود لینک', wz_title:'ویزارد راه‌اندازی', wz_hint:'لینک راه‌اندازی یک تونل را از پنل مقابل (تونل‌ها ← لینک) اینجا بچسبان. تونل با همان نام اینجا ساخته می‌شود و دو پنل در یک قدم برای آن جفت می‌شوند؛ اگر همین تونل از قبل اینجا باشد، فقط جفت می‌شود.', wz_check:'بررسی', wz_create:'ساخت تونل', wz_edit:'اول ویرایش فیلدها', wz_name:'نام تونل (از لینک)', wz_pair:'جفت‌کردن', wz_create_pair:'ساخت و جفت‌کردن', wz_done_both:'تونل ساخته شد و دو پنل جفت شدند', wz_done_pair:'دو پنل برای این تونل جفت شدند', wz_pair_fail:'تونل آماده است ولی جفت‌شدن ناموفق بود', ex_title:'خروجی / ورودی تنظیمات', ex_hint:'همه‌ی تونل‌ها و تنظیمات ایجنت را در یک فایل خروجی بگیر (رمز پنل لازم است چون کلید دارد). ورودی، قبل از اعمال هر چیز پیش‌نمایشِ تغییرات را نشان می‌دهد.', ex_export:'خروجی', ex_import:'ورودی…', ex_prev:'پیش‌نمایش ورودی', ex_new:'جدید', ex_changed:'تغییر کرده', ex_same:'بدون تغییر', ex_invalid:'نامعتبر', ex_apply:'اعمال موارد انتخابی', ex_none:'چیزی برای اعمال نیست', ex_done:'%s از %s اعمال شد',

 cpu:'پردازنده', mem:'حافظه', disk:'دیسک', load:'بار سیستم', uptime:'آپ‌تایم', restarts:'ری‌استارت خودکار', rss:'رم', conns:'اتصال‌ها', rx:'دریافت', tx:'ارسال', cavg:'میانگین', cpeak:'اوج', traffic:'ترافیک', overall_speed:'لحظه‌ای', overall_label:'سرعت کلی', upload:'آپلود', download:'دانلود', sent:'ارسال‌شده', received:'دریافت‌شده', conn_stats:'وضعیت اتصال', conn_local:'کلاینت‌های SOCKS', conn_sessions:'نشست‌های تانل', open_sockets:'سوکت باز', tun_sessions:'نشست زنده', tun_payload:'فقط همین تانل', cores:'هسته', net_title:'شبکه', net_whole:'کل سرور', net_peak:'اوج', net_avg:'میانگین', net_boot:'از زمان بوت', net_hint:'ترافیک کل کارت شبکهٔ این سرور - همهٔ تانل‌ها، کاربران پروکسی و هر چیز دیگر. ترافیک اختصاصی هر تانل روی کارت خودش است.', client:'کلاینت', server:'سرور',
 active:'فعال', inactive:'متوقف', failed:'خراب', activating:'در حال شروع', monitor_down:'سرویس مانیتور اجرا نیست؛ آمار و تاریخچه در دسترس نیست.', journal_err:'خواندن لاگ‌های هسته ممکن نیست:', nocore:'بدون داده‌ی هسته', nocore_hint:'سرویس بالاست ولی هسته هنوز آمار نمی‌دهد. اگر ادامه داشت، احتمالاً نسخه‌ی هسته قدیمی است - آپدیت بزن. هندشیک، ترافیک و دادهٔ ایجنت از همین آمار می‌آیند.',
 events:'رویدادهای اخیر', none:'هنوز چیزی نیست', details:'جزئیات', start:'شروع', stop:'توقف', restart:'ری‌استارت', del:'حذف', edit:'ویرایش', test:'تست لینک', key:'کلید و لینک', link:'لینک راه‌اندازی',
 create:'ساخت تونل', import:'وارد کردن لینک', cancel:'انصراف', delete_btn:'حذف', deleted:'حذف شد', save:'ذخیره', close:'بستن', confirm_del:'تونل «%s» حذف شود؟ سرویس و کانفیگ آن پاک می‌شود.',
 f_name:'نام تونل', f_transport:'نوع انتقال', h_transport:'spoof = UDP+ICMP با منبع جعلی · tcp = TCP استاندارد بدون جعل', f_real:'IP واقعی', f_spoof:'IP جعلی', f_pool:'استخر IP جعلی (با کاما، اختیاری)', f_peerpool:'استخر IP جعلی طرف مقابل (اختیاری)',
 h_peerpool:'همهٔ IPهایی که طرف مقابل ممکن است استفاده کند؛ وگرنه بسته‌هایش دور ریخته می‌شود (allowed_peers).', f_iface:'اینترفیس', f_port:'پورت دیتا', f_icmp:'ICMP ID ‏(۰ تا ۶۵۵۳۵ یا 0x..)',
 f_socks:'پورت SOCKS5', socks_edit:'تغییر پورت SOCKS5', socks_hint:'پورت پروکسی SOCKS5 محلی که اپ‌ها بهش وصل می‌شوند (127.0.0.1). با ذخیره، این تونل ری‌استارت می‌شود و اتصال‌های فعال لحظه‌ای قطع می‌شوند.', f_tun:'تعداد تونل', f_mtu:'MTU', f_cwnd:'CWND اولیه', f_retries:'حداکثر تلاش مجدد', h_retries:'تعداد ارسال مجدد پیش از انصراف (۱ تا ۱۰۰)', f_rto:'حداقل RTO (ms)', h_rto:'کف زمان‌بندی ارسال مجدد؛ در شبکه‌های پرافت/پرتأخیر بالاتر بگذارید (۱۰ تا ۶۰۰۰۰)', f_key:'کلید pre-shared (خالی = ساخت خودکار)', gen:'ساخت', server:'سرور', client:'کلاینت',
 auto:'تشخیص خودکار', saved:'ذخیره شد', created:'تونل ساخته شد', link_hint:'این لینک را در پنل مقابل بچسبان: تونل‌ها ← ویزارد راه‌اندازی. تونل را آنجا با همین نام می‌سازد و دو پنل را جفت می‌کند (کد جفت‌شدنش ۷ روز اعتبار دارد). کلید داخلش است: خصوصی نگهش دار.', fp:'اثر انگشت', show:'نمایش',
 paste_link:'لینک shadowsplit:// را بچسبانید', apply:'اعمال', pw_confirm:'برای نمایش کلید، رمز پنل را وارد کنید', reveal:'نمایش',
 level:'سطح', search:'جستجو', lines:'تعداد خط', auto_refresh:'به‌روزرسانی خودکار', run:'اجرای بررسی', host:'هاست', port:'پورت', running:'در حال اجرا...', avg:'میانگین', handshake_ok:'هندشیک موفق',
 wd:'ری‌استارت دوره‌ای همه‌ی تونل‌ها (سراسری)', wd_hint:'همه‌ی تونل‌های این سرور را با هم و با تایمر ری‌استارت می‌کند. برای زمان‌بندیِ جداگانه‌ی یک تونل از تونل‌ها ← ویرایش ← ری‌استارت زمان‌بندی‌شده استفاده کن. بازیابی خطا مستقل از هر دو کار می‌کند.', chg_pw:'تغییر رمز', old_pw:'رمز فعلی', new_pw:'رمز جدید (حداقل ۱۰ کاراکتر)',
 peer_cfg:'سرور طرف مقابل (سینک خودکار)', peer_hint:'دو پنل را با یک توکنِ مشترک جفت کن. بعد از آن، ویرایش‌های تونل خودکار به طرف مقابل push می‌شود. بینشان HTTPS استفاده کن.', peer_url:'آدرس پنلِ طرف مقابل', peer_token:'توکن مشترک', peer_token_ph:'توکن پنلِ دیگر را بچسبان', peer_pair:'جفت‌کردن', peer_gen:'ساخت توکن', peer_check:'بررسی طرف مقابل', peer_unpair:'قطع جفت', peer_paired:'جفت‌شده', peer_token_hint:'این توکن را در پنلِ دیگر وارد کن (تنظیمات > طرف مقابل)، بعد آدرس Peer هر دو را تنظیم کن.', peer_token_reused:'این پنل از قبل توکن مشترک دارد؛ همان توکن حفظ شد تا تونل‌های قبلی قطع نشوند. این توکن را کپی کن و در پنل دیگر وارد کن.', ps_show_tok:'نمایش توکن', peer_gen_inline:'ساخت', panel_cfg:'آدرس وب‌پنل', panel_cfg_hint:'تغییر پورت/آدرس پنل را ری‌استارت می‌کند — روی آدرس جدید دوباره وصل می‌شوی.', panel_bind:'آدرس Bind', panel_port:'پورت', panel_save:'ذخیره و ری‌استارت پنل', panel_warn:'آدرس پنل عوض و همین حالا ری‌استارت شود؟ باید دوباره وصل شوی.', panel_disable:'غیرفعال‌کردن پنل', panel_dis_warn:'وب‌پنل متوقف و autostart خاموش شود؟ این نشست بسته می‌شود؛ دوباره فعال‌کردن: shadowsplit panel enable', panel_disabled:'در حال غیرفعال‌کردن پنل…',
 lang:'زبان', copy_failed:'کپی خودکار نشد - متن را انتخاب کن و Ctrl/Cmd+C بزن', peer_pulls:'از طریق تونلش می‌گیرد', copied:'کپی شد', copy:'کپی', not_listening:'SOCKS5 در حال شنیدن نیست', last_est:'آخرین هندشیک', ago:'پیش', never:'هرگز', build:'نسخه', role:'نقش',
 note_key:'کلید پیش‌اشتراکی هر بسته را احراز هویت می‌کند (HMAC). هر دو طرف باید کلید یکسان داشته باشند.', srv_test_hint:'۱۰ ثانیه به بسته‌های کلاینت گوش می‌دهد. همین‌جا اجرا را بزنید و هم‌زمان تست را روی کلاینت اجرا کنید.', no_tunnels:'هنوز تونلی نیست.', warnings:'هشدارها', upl_used_total:'مصرف پروکسی (کل)', upl_used_today:'مصرف پروکسی امروز', upl_used_month:'مصرف پروکسی این ماه', upl_used_hint:'بایت‌هایی که از پروکسی فرستاده شده (فریم‌های ارسال)؛ سربار TCP و پروتکل خود پروکسی شمرده نمی‌شود، پس مصرف واقعی کمی بیشتر است.', ps_pulled:'وصل: پنل مقابل از طریق تونلش pull می‌کند', upd_route:'مسیر آپدیت', upd_route_hint:'آپدیت از کجا دانلود شود. پیش‌فرض از تونل خود این سرور (اگر بالاست)؛ اگر نه از پروکسی SOCKS5 زیر؛ اگر هیچ‌کدام نشد مستقیم.', upd_via_tunnel:'اول از تونل محلی', upd_proxy:'پروکسی SOCKS5 (user:password@host:port، اختیاری)', upd_via:'از طریق', rv_title:'تست SOCKS5 معکوس', rv_listen:'پروکسی روی این سرور', rv_target:'مقصد در سمت ایران (host:port)', rv_test:'تست', rv_testing:'در حال تست…', rv_ok:'داده از تونل برگشت', rv_hint:'همان مسیری که برنامه‌ات می‌رود را طی می‌کند: پروکسی محلی، تصمیم سمت ایران (اول لیست مقصدهای مجاز، بعد اتصال) و بایت‌هایی که برمی‌گردد. مقصد باید در سمت ایران مجاز شده باشد.', rvs_proxy:'پروکسی محلی جواب داد', rvs_verdict:'سمت ایران قبول کرد و وصل شد', rvs_data:'داده برگشت', rve_proxy_down:'روی آدرس پروکسی معکوس چیزی گوش نمی‌دهد - تنظیم را ذخیره و تونل را ری‌استارت کن', rve_auth:'پروکسی نام کاربری/رمز را رد کرد', rve_denied:'ایران رد کرد: مقصد در «مقصدهای مجاز» آن نیست', rve_refused:'ایران نتوانست وصل شود: آنجا روی آن پورت چیزی گوش نمی‌دهد', rve_unreachable:'از سمت ایران جوابی نیامد: تونل قطع است، نام آنجا resolve نمی‌شود، یا سمت ایران آپدیت نیست / لیست مجازش خالی است', rve_general:'سمت ایران خطا گزارش کرد', rve_no_data:'وصل شد ولی سرویس چیزی برنگرداند (شاید TLS یا پروتکل دیگری می‌خواهد)', upd_tok:'توکن گیت‌هاب (ریپوی خصوصی)', upd_tok_hint:'توکن دسترسی شخصی با اجازه‌ی خواندن ریپو؛ توکن fine-grained فقط با Contents: read کافی است. فقط روی همین سرور (با مجوز 0600) ذخیره می‌شود، دیگر نمایش داده نمی‌شود و هرگز در خط فرمان نمی‌آید. خالی بگذار تا توکن ذخیره‌شده بماند.', upd_tok_del:'حذف توکن ذخیره‌شده', upd_tok_del_ask:'توکن ذخیره‌شده حذف شود؟ آپدیت از ریپوی خصوصی تا وقتی دوباره توکن نگذاری شکست می‌خورد.',
 sec_uplink:'مسیر ارسال (این سمت ← سرور)', f_uplink:'مسیر ارسال', h_uplink:'اسپوف مستقیم = بسته‌های با مبدأ جعلی، مثل قبل. از طریق پروکسی SOCKS5 = هر چه این سمت می‌فرستد با TCP از یک پروکسی محلی می‌گذرد؛ سرور همچنان با بسته‌های اسپوف‌شده جواب می‌دهد، پس پروکسی فقط ترافیک کوچک ارسال را حمل می‌کند.', up_direct:'اسپوف مستقیم', up_split:'از طریق پروکسی SOCKS5', f_upsport:'پورت ارسال سرور', h_upsport:'پورت TCP که سرور برای ارسال گوش می‌دهد (پذیرش ارسال روی TCP). پیش‌فرض 8443؛ باید روی سرور باز باشد.', f_upproxy:'آدرس پروکسی (host:port)', h_upproxy:'مثلاً 127.0.0.1:10808 (Xray). خالی = TCP ساده بدون پروکسی.', f_upuser:'نام کاربری پروکسی (اختیاری)', f_uppass:'رمز پروکسی (اختیاری)', h_uppass:'دیگر نمایش داده نمی‌شود. برای نگه‌داشتن رمز ذخیره‌شده خالی بگذار.', f_upconns:'تعداد اتصال ارسال (۱ تا ۴)', f_upack:'ادغام ACK (۱ تا ۸)', h_upack:'۱ = خاموش. مقدار بالاتر حجم پروکسی را کم می‌کند ولی سرعت گرفتنِ دانلود را کندتر می‌کند.', sec_uplink_srv:'شنونده‌ی ارسال', f_uplisten:'پذیرش ارسال روی TCP', up_off:'خاموش', up_on:'روشن', f_upport:'پورت TCP ارسال', h_upport:'این پورت TCP را در فایروال سرور / پنل ارائه‌دهنده باز کن. باید با پورت کلاینت یکی باشد (خودکار سینک می‌شود).', upl_title:'ارسال از طریق پروکسی', upl_state:'وضعیت', upl_up:'وصل', upl_down:'قطع', upl_rtt:'تأخیر رفت‌وبرگشت ارسال', upl_reconn:'اتصال مجدد', upl_share:'سهم پروکسی از دانلود', upl_mult:'صرفه‌جویی حجم', upl_test:'تست ارسال', upl_testing:'در حال تست…', upl_ok:'مسیر ارسال کار می‌کند', upl_srv:'شنونده‌ی ارسال', upl_clients:'اتصال‌های باز', upl_fails:'هندشیک‌های ناموفق', upl_port:'پورت', upl_fw:'این پورت TCP را در فایروال / پنل ارائه‌دهنده باز کن.', ust_proxy_reachable:'پروکسی در دسترس است', ust_proxy_connect:'اتصال به سرور برقرار شد', ust_handshake:'هندشیک (کلید پذیرفته شد)', ust_keepalive:'رفت‌وبرگشت', ue_proxy_unreachable:'پروکسی در دسترس نیست - Xray/V2Ray را روشن کن یا آدرس پروکسی را درست کن', ue_proxy_timeout:'پاسخی در زمان مقرر نیامد - پروکسی یا سرور جواب نمی‌دهد', ue_proxy_auth:'پروکسی نام کاربری/رمز را رد کرد', ue_proxy_rejected:'پروکسی اجازه‌ی اتصال به سرور را نداد', ue_server_port_closed:'پورت ارسال سرور بسته است - «پذیرش ارسال روی TCP» را در سرور روشن و پورت را در فایروالش باز کن', ue_proxy_protocol:'این آدرس یک پروکسی SOCKS5 نیست', ue_handshake_failed:'هندشیک شکست خورد - pre_shared_key فرق دارد یا این پورت، پورت ارسال Shadow Split نیست', ue_handshake_timeout:'هندشیک به موقع تمام نشد', ue_io:'خطای شبکه', hc_no_core:'هسته‌ی نصب‌شده ارسال split را ندارد', hh_no_core:'Update را اجرا کن تا هسته uplink_mode=split را پشتیبانی کند', hc_proxy_ok:'پروکسی ارسال {proxy} در دسترس است', hc_proxy_down:'پروکسی ارسال {proxy} در دسترس نیست', hh_proxy_down:'پروکسی (Xray/V2Ray) را روشن کن یا آدرس را در تنظیمات ارسال تونل درست کن', hc_no_stats:'هنوز آماری از ارسال نیست', hh_no_stats:'چند ثانیه بعد از (ری)استارت تونل صبر کن، بعد «تست ارسال» را بزن', hc_conns:'اتصال‌های ارسال وصل: {up} از {want}', hh_conns:'با «تست ارسال» ببین کدام مرحله خراب است (پروکسی، پورت سرور یا کلید)', hc_no_downlink:'هیچ بسته‌ی اسپوف‌شده‌ای از دانلود نرسیده', hh_no_downlink:'بسته‌های جعلی سرور به این میزبان نمی‌رسند: rp_filter را بررسی کن (net.ipv4.conf.all.rp_filter=0) و اینکه ارائه‌دهنده ترافیک اسپوف ورودی را دور نمی‌ریزد', hc_downlink_ok:'بسته‌های اسپوف‌شده‌ی دانلود می‌رسند', hc_rtt:'رفت‌وبرگشت ارسال از پروکسی {ms} میلی‌ثانیه', hc_share:'پروکسی {pct}٪ از بایت‌های دانلودشده را حمل می‌کند', hc_flaps:'ارسال {n} بار دوباره وصل شد', hh_flaps:'پروکسی یا مسیر تا سرور ناپایدار است', hc_listen_ok:'شنونده‌ی ارسال روی TCP {port} بالاست', hc_listen_down:'چیزی روی TCP {port} گوش نمی‌دهد', hh_listen_down:'تونل را ری‌استارت کن و آزاد بودن پورت را بررسی کن', hc_fw:'پورت TCP {port} را در فایروال / پنل ارائه‌دهنده باز کن', hh_fw:'کلاینت‌های split از طریق پروکسی خود به این پورت وصل می‌شوند', hc_srv_conns:'اتصال‌های ارسال باز: {n}', hh_srv_conns:'الان هیچ کلاینت split وصل نیست', hc_auth_failed:'{n} هندشیک ارسال ناموفق بود', hh_auth_failed:'کلاینتی با pre_shared_key اشتباه یا یک اسکنر به این پورت می‌زند', hc_mm_listen:'ارسال split اینجا روشن است ولی سرور برایش گوش نمی‌دهد', hh_mm_listen:'در سرور «پذیرش ارسال روی TCP» را روشن کن، یا این تونل را دوباره ذخیره کن تا سینک شود', hc_mm_port:'پورت ارسال فرق دارد: اینجا {here}، سرور {there}', hh_mm_port:'پورت ارسال را در هر دو طرف یکسان کن', hc_mm_key:'pre_shared_key با سرور فرق دارد (هندشیک ارسال شکست می‌خورد)', hh_mm_key:'کلید را از یک پنل به دیگری کپی کن',
 act_start_ok:'تونل %s شروع شد', act_stop_ok:'تونل %s متوقف شد', act_restart_ok:'تونل %s ری‌استارت شد', working:'در حال انجام…',
 adv_tuning:'تنظیمات پیشرفته کارایی و پایداری', adv_tuning_sub:'MTU، CWND، تلاش مجدد، RTO، تحمل جابجایی، ری‌استارت زمان‌بندی‌شده',
 up_direct_desc:'ارسال مستقیم با بسته‌های مبدأ جعلی به سرور.', up_split_desc:'ارسال آپ‌لینک از طریق یک پروکسی SOCKS5 دستی (مثل Xray).', up_bridge:'اتصال از طریق Bridge', up_bridge_desc:'ایمپورت WireGuard یا OpenVPN — ساخت و تست خودکار SOCKS5 محلی و اتصال به تونل.',
 br_title:'بریج یکپارچه (Bridge)', br_connect:'اتصال از طریق Bridge', br_disconnect:'قطع بریج', br_switch:'تغییر بریج', br_manage:'بریج', br_none:'هنوز بریج یکپارچه‌ای ساخته نشده است.', br_cta_title:'مسیر ارسال پایدارتر می‌خواهید؟', br_cta_hint:'کانفیگ WireGuard (.conf) یا OpenVPN (.ovpn) را همین‌جا وارد کنید — Shadow Split آن را در namespace ایزوله بالا می‌آورد، عبور واقعی ترافیک را تست می‌کند و خودکار به آپ‌لینک تونل وصل می‌کند.',
 br_tab_new:'ایمپورت WG / OpenVPN', br_tab_exist:'انتخاب بریج موجود', br_name:'نام بریج (اختیاری)', br_name_ph:'خودکار (مثلاً br-main)', br_cfg_lbl:'کانفیگ WireGuard (.conf) یا OpenVPN (.ovpn)', br_cfg_ph:'متن [Interface] ... یا پروفایل OpenVPN را بچسبانید یا فایل انتخاب کنید', br_load_file:'بارگذاری فایل .conf / .ovpn', br_detected:'تشخیص‌داده‌شده', br_user:'نام کاربری OpenVPN (در صورت نیاز)', br_pass:'رمز عبور OpenVPN (در صورت نیاز)', br_go:'اتصال و راستی‌آزمایی', br_connecting:'در حال راه‌اندازی VPN ایزوله و تست SOCKS5…', br_connected:'بریج راستی‌آزمایی شد و خودکار به تونل وصل گردید', br_connected_warn:'بریج به تونل وصل شد (تست اتصال هنوز کامل نشده — جزئیات را ببینید)', br_unlinked:'بریج قطع شد و تونل به حالت مستقیم برگشت', br_verify:'تست اتصال', br_verifying:'در حال تست…', br_restart:'ری‌استارت بریج', br_delete:'حذف بریج', br_del_ask:'بریج «%s» حذف شود؟ تونل‌های متصل به آن به حالت مستقیم برمی‌گردند.',
 br_st_healthy:'سالم', br_st_connecting:'در حال اتصال', br_st_starting:'در حال شروع', br_st_degraded:'ناپایدار', br_st_recovering:'در حال بازیابی', br_st_down:'قطع', br_st_stopped:'متوقف', br_st_error:'خطا',
 br_endpoint:'مقصد VPN', br_local:'پروکسی SOCKS5 داخلی', br_bound:'تونل‌های متصل', br_no_exist:'هنوز بریج ذخیره‌شده‌ای نیست — از تب ایمپورت یک کانفیگ WireGuard یا OpenVPN اضافه کنید.', br_pick:'انتخاب بریج', br_disc_stop:'اگر تونل دیگری از این بریج استفاده نمی‌کند، آن را هم متوقف کن',
 bridges:'بریج‌ها', br_page_sub:'مدیریت بریج‌های WireGuard و OpenVPN، لود بالانسر چندبریجی، میزان مصرف ترافیک و سلامت اتصال.',
 br_add:'افزودن بریج', br_test_all:'تست همه', br_options:'آپشن‌ها', br_bind_tun:'اتصال به تونل', br_start:'شروع', br_stop:'توقف',
 br_kpi_active:'بریج‌های سالم', br_kpi_usage:'میزان مصرف کل', br_kpi_conns:'اتصال‌های فعال', br_kpi_lb:'لود بالانسر',
 br_total_conns:'کل نشست‌ها', br_fails:'خطاها', br_share:'سهم ترافیک', br_usage:'مصرف و ترافیک', br_pool_in:'عضو لود بالانسر', br_pool_out:'خارج از لود بالانسر',
 br_lb_title:'لود بالانسر بریج‌ها (Load Balancer)', br_lb_hint:'ترافیک را بین چند بریج سالم پخش یا به صورت خودکار Failover کنید و از یک آدرس SOCKS5 محلی تحویل بگیرید.',
 br_lb_enable:'فعال‌سازی لود بالانسر', br_lb_mode:'استراتژی تقسیم بار', br_lb_port:'پورت SOCKS5 محلی',
 br_lb_m_failover:'پشتیبان خودکار (بر اساس اولویت)', br_lb_m_latency:'کمترین پینگ (Lowest Ping)', br_lb_m_fastest:'بهترین سرعت و کمترین پینگ (هوشمند)', br_lb_m_rr:'چرخشی (Round-Robin)', br_lb_m_lc:'کمترین اتصال (Least-Conn)', br_lb_m_weighted:'وزن‌دار (Weighted)', br_lb_m_aggregate:'تجمیع پهنای باند (Aggregate)',
 br_lb_sticky:'چسبندگی نشست (Sticky — هر کلاینت روی یک بریج)', br_lb_kill:'قطع اتصال‌های باز هنگام افتادن بریج',
 br_lb_adv:'تنظیمات پیشرفته Failover و زمان‌انتظار', br_lb_attempts:'تعداد تلاش Failover (۱ تا ۸)', br_lb_dial:'زمان‌انتظار اتصال (ms)', br_lb_total:'کل بودجه زمانی (ms)',
 br_lb_save:'ذخیره و اعمال', br_lb_verify:'تست لود بالانسر', br_lb_bind:'اتصال تونل به لود بالانسر', br_lb_pool_opt:'استخر لود بالانسر (Failover و تقسیم بار خودکار)',
 br_opt_title:'تنظیمات بریج', br_opt_weight:'وزن (۱ تا ۱۰۰)', br_opt_prio:'اولویت (۱ تا ۱۰۰، کمتر = اولویت بالاتر)', br_opt_inlb:'عضویت در استخر لود بالانسر', br_opt_mtu:'MTU (۰ = خودکار)', br_opt_port:'پورت SOCKS5 محلی', br_opt_probes:'آدرس‌های تست سلامت (هر خط host:port)',
 br_bind_title:'اتصال تونل به بریج', br_bind_pick:'تونل کلاینت', br_bind_none:'تونل کلاینت spoof برای اتصال موجود نیست.', br_bind_go:'اتصال و ری‌استارت تونل',
 br_empty_title:'هنوز هیچ بریجی تنظیم نشده است', br_empty_hint:'یک یا چند کانفیگ WireGuard (.conf) یا OpenVPN (.ovpn) وارد کنید تا پروکسی SOCKS5 ایزوله بسازد و با لود بالانسر مدیریت شود.',
 br_tab_configs:'کانفیگ‌های VPN', br_tab_lb:'لود بالانسر', br_tab_mon:'پایش و مصرف',
 br_import_multi:'افزودن گروهی VPN', br_import_sub:'چند فایل WireGuard (.conf) یا OpenVPN (.ovpn) را همزمان انتخاب کنید یا متن کانفیگ را پایین بچسبانید.',
 br_pick_files:'انتخاب چند فایل .conf / .ovpn', br_paste_add:'افزودن متن به لیست', br_queue:'کانفیگ‌های آماده ایمپورت', br_queue_empty:'یک یا چند فایل .conf / .ovpn از بالا انتخاب کنید، یا متن کانفیگ را بچسبانید و «افزودن» را بزنید.',
 br_add_all_lb:'افزودن همه به استخر لود بالانسر', br_auto_en_lb:'روشن کردن خودکار لود بالانسر', br_auto_bind:'اتصال به تونل کلاینت (اختیاری)', br_auto_bind_none:'فعلاً متصل نشود',
 br_import_go:'ایمپورت %s کانفیگ', br_imported_ok:'%s بریج با موفقیت اضافه شد', br_shared_auth:'نام کاربری و رمز OpenVPN (برای فایل‌های OpenVPN)',
 br_flow_in:'تونل‌های کلاینت', br_flow_lb:'لود بالانسر', br_flow_out:'استخر فعال', br_flow_no_tun:'تونلی متصل نیست', br_flow_no_pool:'عضوی در استخر نیست',
 br_lb_tunnels:'تونل‌های متصل به لود بالانسر', br_lb_tunnels_hint:'با زدن تیک هر تونل، مسیر ارسال (Uplink) آن مستقیم به این لود بالانسر وصل می‌شود.', br_lb_members:'اعضای استخر لود بالانسر', br_lb_members_hint:'تیک هر کانفیگ را بزنید تا وارد یا خارج از لود بالانسر شود.',
 br_lb_desc_failover:'از بریج سالم با بالاترین اولویت (عدد P کمتر) استفاده می‌کند و هنگام قطعی خودکار سوئیچ می‌شود.',
 br_lb_desc_latency:'همیشه اتصال جدید را به بریج سالمی می‌فرستد که کمترین پینگ (میلی‌ثانیه) را دارد و در صورت قطعی خودکار به بعدی سوئیچ می‌شود.',
 br_lb_desc_fastest:'حالت هوشمند: همزمان کمترین پینگ و کمترین شلوغی/بیشترین سرعت آزاد هر بریج را محاسبه می‌کند تا بهترین سرعت و کمترین پینگ را بدهد.',
 br_lb_desc_rr:'هر اتصال جدید را به صورت چرخشی و مساوی بین بریج‌های سالم پخش می‌کند.',
 br_lb_desc_lc:'اتصال جدید را به بریج سالمی می‌فرستد که کمترین اتصال فعال را دارد.',
 br_lb_desc_weighted:'ترافیک را بر اساس وزن (W) هر بریج بین آن‌ها تقسیم می‌کند.',
 br_lb_desc_aggregate:'بار را بر اساس نسبت پهنای باند لحظه‌ای به وزن، بین همه بریج‌های سالم تجمیع می‌کند.',
 br_uplink_strip:'مسیر ارسال (Uplink)', br_uplink_change:'تغییر مسیر', br_uplink_direct:'اسپوف مستقیم (پیش‌فرض)', br_uplink_manual:'پروکسی SOCKS5 دستی', br_manage_all:'مدیریت بریج‌ها',
 br_err_refused:'پورت SOCKS5 محلی هنوز در حال شنیدن نیست (سرویس بریج روی سرور لینوکس باید فعال باشد).', br_col_cfg:'کانفیگ', br_col_status:'وضعیت', br_col_checks:'تست‌ها', br_col_dl:'دانلود', br_col_ul:'آپلود', br_col_route:'مسیر دهی', br_avg_rtt:'میانگین پینگ', br_in_lb_short:'عضو LB', br_test_short:'تست', br_edit_short:'تنظیم',
 disconnected:'قطع', tb_pend:'در انتظار', clear_proxy_pass:'حذف رمز ذخیره‌شده (بدون رمز)', h_uppass_opt:'اختیاری — اگر پروکسی SOCKS5 رمز ندارد خالی بگذارید.',
 br_tab_tun:'تانل دیگر', br_tun_pick:'انتخاب تانل دیگر روی همین پنل به‌عنوان اپلینک SOCKS5', br_tun_none:'تانل کلاینت دیگری با پورت SOCKS5 روی این پنل وجود ندارد.',
 br_tun_card:'تانل‌های همین پنل (قابل استفاده به‌عنوان اپلینک)', br_tun_use:'استفاده به‌عنوان اپلینک', br_tun_lbl:'تانل',
 tun_test_card:'تست اتصال و اسپیدتست تانل', tun_link_test:'تست لینک', tun_quick_proxy:'پر کردن سریع از تانل دیگر:',
 upd_cancel:'توقف آپدیت', upd_cancel_ask:'آپدیت در حال اجرا متوقف شود؟ فرآیند بیلد فوراً قطع می‌شود.', upd_cancelled:'آپدیت متوقف شد',
 br_tab_direct:'اسپوف مستقیم', br_tab_manual:'پروکسی SOCKS5 دستی', up_path_title:'مسیر ارسال (Uplink)',
 br_direct_hint:'ارسال مستقیم بسته‌ها با IP جعلی (بدون پروکسی و بدون بریج). اگر بریجی متصل باشد قطع می‌شود.', br_direct_go:'تغییر به حالت مستقیم',
 br_manual_hint:'مسیر ارسال (آپ‌لینک) از طریق یک پروکسی SOCKS5 دلخواه (مثل Xray یا هر پروکسی محلی). اگر پروکسی رمز ندارد نام کاربری و رمز را خالی بگذارید.', br_manual_go:'ذخیره پروکسی SOCKS5',
 br_switched_direct:'به حالت اسپوف مستقیم تغییر کرد', br_switched_manual:'به پروکسی SOCKS5 دستی تغییر کرد',
}};
/* Global app state: current view, csrf token, last /api/overview payload, language, log filters... */
const S = {csrf:'', meta:null, ov:null, view:'overview', lang:'', logs:{name:'', level:'', q:'', n:300, auto:true}, modal:0, timer:null, logTimer:null};
S.lang = localStorage.getItem('lang') || ((navigator.language||'').toLowerCase().startsWith('fa') ? 'fa' : 'en');
if(!TR[S.lang]) S.lang = 'en';
/* i18n lookup: t('key') -> current-language string, falling back to English */
const t = k => ((TR[S.lang]||TR.en)[k] ?? TR.en[k] ?? k);

/* ---------- helpers ---------- */
/* ════ h() — the hyperscript DOM-builder used by every page/component below ════ */
function h(tag, attrs, ...kids){
  const e=document.createElement(tag);
  for(const [k,v] of Object.entries(attrs||{})){
    if(v===false||v==null) continue;
    if(k==='class') e.className=v; else if(k==='text') e.textContent=v;
    else if(k.startsWith('on')) e.addEventListener(k.slice(2),v);
    else if(k==='value'||k==='checked'||k==='disabled'||k==='selected') e[k]=v;
    else e.setAttribute(k,v===true?'':v);
  }
  for(const c of kids.flat(Infinity)){ if(c==null||c===false) continue; e.append(c.nodeType?c:document.createTextNode(String(c))); }
  return e;
}
/* Formatting helpers: bytes, rate, duration, time-of-day */
const fmtB=n=>{n=+n||0;const u=['B','KB','MB','GB','TB'];let i=0;while(n>=1024&&i<4){n/=1024;i++}return (i?n.toFixed(1):Math.round(n))+' '+u[i]};
const fmtR=n=>fmtB(n)+'/s';
const fmtD=s=>{s=Math.floor(+s||0);const d=Math.floor(s/86400),hh=Math.floor(s%86400/3600),m=Math.floor(s%3600/60);return d?`${d}d ${hh}h`:hh?`${hh}h ${m}m`:m?`${m}m ${s%60}s`:`${s}s`};
const fmtT=ts=>new Date(ts*1000).toLocaleTimeString([], {hour12:false});
function apiBase(){
  const p=(location.pathname||'/').replace(/\/index\.html$/,'').replace(/\/+$/,'');
  return p&&p!=='/'?p:'';
}
/* ════ api() — fetch wrapper: adds CSRF token, respects custom URL path prefix, parses JSON, redirects to login on 401 ════ */
async function api(method,path,body){
  const o={method,headers:{'Content-Type':'application/json'},credentials:'same-origin'};
  if(method!=='GET') o.headers['X-CSRF-Token']=S.csrf;
  if(body!==undefined) o.body=JSON.stringify(body);
  const url=path.startsWith('/api/')?(apiBase()+path):path;
  const r=await fetch(url,o);let j={};try{j=await r.json()}catch(e){}
  const uv=r.headers.get('X-UI-Version');
  if(uv&&UIV&&uv!==UIV&&!window.__rl){window.__rl=1;location.reload();return new Promise(()=>{})}
  if(r.status===401&&path!=='/api/login'){stopTimers();renderLogin();throw Object.assign(new Error('login'),{handled:true})}
  if(!r.ok) throw Object.assign(new Error(j.error||('HTTP '+r.status)),{data:j});
  return j;
}
/* "Dynamic Island" notification — same toast(msg,bad) signature as before, so every
   existing call site (save/start/stop/restart/delete/... ~100 of them) keeps working
   unchanged; only the presentation (floating glass pill, top-center) changed. */
function toast(msg,bad){
  let host=document.getElementById('toasts');
  if(!host){host=h('div',{id:'toasts','aria-live':'polite'});document.body.append(host)}
  const e=h('div',{class:'toast'+(bad?' bad':'')},ico(bad?'alert':'check'),h('span',{text:msg}));
  host.append(e);
  setTimeout(()=>{e.classList.add('out');e.addEventListener('animationend',()=>e.remove(),{once:true})},bad?6000:2800);
}
/* Clipboard-copy helper (used by "copy" buttons throughout) */
async function copy(text){
  let ok=false;
  try{if(navigator.clipboard&&window.isSecureContext){await navigator.clipboard.writeText(text);ok=true}}catch(e){}
  if(!ok){   // plain http, a self-signed page or a blocked permission: the old textarea route
    const ta=h('textarea',{readonly:'',class:'copyghost'});ta.value=text;document.body.append(ta);ta.focus();ta.select();
    try{ta.setSelectionRange(0,text.length);ok=document.execCommand('copy')}catch(e){ok=false}
    ta.remove();
  }
  toast(ok?t('copied'):t('copy_failed'),!ok);
  return ok;
}
/* Dark/light toggle (sidebar footer button) */
function toggleTheme(){UI.theme=effTheme()==='light'?'dark':'light';saveUI();applyUI();renderShell()}
function stopTimers(){clearInterval(S.timer);clearInterval(S.logTimer);S.timer=S.logTimer=null}
function fill(el,...kids){el.replaceChildren(...kids.flat(Infinity).filter(c=>c!=null&&c!==false))}
/* Sets <html lang>/<html dir> for the current language (RTL for fa) */
function applyLang(){document.documentElement.lang=S.lang;document.documentElement.dir=S.lang==='fa'?'rtl':'ltr'}

/* ---------- modal ---------- */
/* Generic modal/dialog system (.overlay + .modal), used by every *Modal() function below */
function openModal(content){
  closeModal();S.modal=1;
  const ov=h('div',{class:'overlay',id:'ovl',onclick:e=>{if(e.target===ov)closeModal()}},h('div',{class:'modal'},content));
  document.body.append(ov);return ov;
}
function closeModal(){const o=document.getElementById('ovl');if(o)o.remove();S.modal=0}
/* ---- Styled confirm dialog (openModal-based), for migrating destructive actions off
   the blocking native confirm() one at a time — see del() for the reference call. ---- */
function confirmModal(msg,confirmLabel,onYes,danger){
  const yes=btn({variant:danger?'danger':'primary',icon:danger?'alert':'check',label:confirmLabel,onclick:async()=>{
    yes.disabled=true;const ic=yes.firstChild;yes.replaceChild(spin(),ic);
    try{await onYes()}finally{closeModal()}
  }});
  openModal([h('p',{class:'hint',text:msg}),h('div',{class:'row acts'},yes,btn({label:t('cancel'),onclick:closeModal}))]);
}

/* ---------- login ---------- */
/* ════════════════════════ LOGIN PAGE ════════════════════════ */
function renderLogin(){
  stopTimers();
  const ex=document.getElementById('pw');if(ex&&ex.value&&document.querySelector('.loginwrap'))return;
  applyLang();closeModal();
  const root=document.getElementById('app');root.replaceChildren();
  const user=h('input',{type:'text',name:'username',autocomplete:'username',value:'admin',class:'sr',tabindex:'-1','aria-hidden':'true'});
  const pw=h('input',{type:'password',name:'password',id:'pw',autocomplete:'current-password',placeholder:t('password'),required:true});
  const err=h('div',{class:'err'});
  const chk=h('input',{type:'checkbox',checked:true,id:'rem'});
  const rem=h('label',{class:'rem'},chk,h('span',{text:t('remember')}));
  const submitBtn=btn({variant:'primary',icon:'login',label:t('login'),type:'submit'});
  const form=h('form',{method:'post',action:'#',autocomplete:'on'},user,h('label',{class:'f'},h('span',{text:t('password')}),pw),rem,err,submitBtn);
  form.addEventListener('submit',async e=>{e.preventDefault();err.textContent='';submitBtn.disabled=true;
    const ic=submitBtn.firstChild;submitBtn.replaceChild(spin(),ic);
    try{const r=await api('POST','/api/login',{password:pw.value,remember:chk.checked});S.csrf=r.csrf;boot()}
    catch(x){err.textContent=x.message;submitBtn.disabled=false;submitBtn.replaceChild(ic,submitBtn.firstChild)}});
  root.append(h('div',{class:'loginwrap'},h('div',{class:'login'},h('div',{class:'logo'},h('i',{class:'lmark lmark-lg','aria-hidden':'true'}),h('span',{},h('b',{text:'Shadow'}),' Split')),h('div',{class:'card'},form))));
  pw.focus();
}

/* ---------- shell ---------- */
/* Boot sequence: check session, load /api/meta, then render the shell (or fall back to login) */
async function boot(){
  try{
    const s=await api('GET','/api/session');S.csrf=s.csrf;
    S.meta=await api('GET','/api/meta');
  }catch(e){if(!e.handled)renderLogin();return}
  renderShell();
}
/* DEAD CODE: positions the old .dind bottom-dock indicator — matching dead-CSS note
   is in panel.css near "nav.dock". Only ever called via a resize listener that
   queries 'nav.dock', which current markup never creates. Safe to delete in Phase B. */
function placeDock(nav){
  if(!nav) return;
  const ind=nav.querySelector('.dind'),on=nav.querySelector('button.on'); if(!ind||!on) return;
  const old=window.__dnav;
  // start the new indicator exactly where the old one was (no transition), THEN move it
  ind.style.transition='none';
  if(old){ind.style.left=old.l+'px';ind.style.width=old.w+'px'}
  const L=on.offsetLeft,W=on.offsetWidth;
  if(!old){ind.style.left=L+'px';ind.style.width=W+'px'}
  void ind.offsetWidth;
  ind.style.transition='';
  if(old) requestAnimationFrame(()=>{ind.style.left=L+'px';ind.style.width=W+'px'});
  window.__dnav={l:L,w:W};
}
addEventListener('resize',()=>{const n=document.querySelector('nav.dock');if(n){window.__dnav=null;placeDock(n)}});
/* ---------- app shell: sidebar + top bar (bottom nav on phones) ---------- */
/* Inline SVG icon library (CLAUDE.md requires icons = inline SVG, no icon fonts/sprites) */
const ICONS={
  check:'M4 12l5 5L20 6',
  alert:'M12 2L2 20h20L12 2z M12 9v5 M12 17h.01',
  login:'M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4 M10 17l5-5-5-5 M15 12H3',
  overview:'M3 3h7v7H3z M14 3h7v7h-7z M14 14h7v7h-7z M3 14h7v7H3z',
  tunnels:'M7 7h13 M16 3l4 4-4 4 M17 17H4 M8 13l-4 4 4 4',
  bridges:'M4 7a3 3 0 1 0 6 0 3 3 0 0 0-6 0z M14 7a3 3 0 1 0 6 0 3 3 0 0 0-6 0z M9 17a3 3 0 1 0 6 0 3 3 0 0 0-6 0z M7 10v2a2 2 0 0 0 2 2h6a2 2 0 0 0 2-2v-2 M12 14v0',
  events:'M4 6h16 M4 12h16 M4 18h10',
  logs:'M4 5h16v14H4z M7 10l3 2-3 2 M12 15h5',
  health:'M3 12h4l2-6 4 12 2-6h6',
  diagnose:'M11 4a7 7 0 1 0 0 14 7 7 0 0 0 0-14z M20 20l-4-4',
  settings:'M4 7h9 M17 7h3 M4 17h3 M11 17h9 M15 4v6 M9 14v6',
  chev:'M15 6l-6 6 6 6',
  sun:'M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8z M12 2v2 M12 20v2 M4.9 4.9l1.4 1.4 M17.7 17.7l1.4 1.4 M2 12h2 M20 12h2 M4.9 19.1l1.4-1.4 M17.7 6.3l1.4-1.4',
  moon:'M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5z',
  out:'M9 4H5v16h4 M16 8l4 4-4 4 M20 12H9',
  more:'M5 12h.01 M12 12h.01 M19 12h.01',
  history:'M3 12a9 9 0 1 0 3-6.7 M3 4v5h5 M12 7v5l3 2',
  cpu:'M6 6h12v12H6z M9 9h6v6H9z M9 2v4 M15 2v4 M9 18v4 M15 18v4 M2 9h4 M2 15h4 M18 9h4 M18 15h4',
  ram:'M3 8h18v8H3z M7 8v8 M11 8v8 M15 8v8',
  disk:'M4 6c0-1.7 3.6-3 8-3s8 1.3 8 3-3.6 3-8 3-8-1.3-8-3z M4 6v12c0 1.7 3.6 3 8 3s8-1.3 8-3V6',
  clock:'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18z M12 7v5l3 2',
  restart:'M20 12a8 8 0 1 1-2.3-5.7 M20 4v5h-5',
  net:'M3 17l6-6 4 4 8-8 M15 7h6v6',
  plus:'M12 5v14 M5 12h14',
  globe:'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18z M3 12h18 M12 3c3 3.5 3 14.5 0 18 M12 3c-3 3.5-3 14.5 0 18',
  send:'M21 3L3 11l7 3 3 7z M10 14l11-11',
  shield:'M12 3l8 3v6c0 5-3.5 8-8 9-4.5-1-8-4-8-9V6z',
  download:'M12 4v11 M7 11l5 5 5-5 M4 20h16',
  brush:'M4 20c3 0 5-1 5-4a3 3 0 0 0-3-3c-2 0-2 3-2 4 0 1-1 3 0 3z M9 13l9-9a2.1 2.1 0 0 1 3 3l-9 9',
  panel:'M3 4h18v16H3z M3 9h18 M8 9v11'
};
/* Wraps an ICONS entry in an <svg class="ico"> */
function ico(n){
  const ns='http://www.w3.org/2000/svg',sv=document.createElementNS(ns,'svg'),p=document.createElementNS(ns,'path');
  sv.setAttribute('viewBox','0 0 24 24');sv.setAttribute('class','ico');sv.setAttribute('aria-hidden','true');
  p.setAttribute('d',ICONS[n]||'');sv.append(p);return sv;
}
/* ---- Shared button builder (btn()) — gradient/icon/loading-spinner button used by
   new/updated call sites; existing raw h('button',{class:'btn ...'}) calls keep
   working unchanged (base .btn/.pri/.dng CSS applies to both). ---- */
function spin(){return h('span',{class:'spin','aria-hidden':'true'})}
/* Swaps a btn()-built button's leading icon for a spinner (and back), for buttons
   whose busy state is driven by polling rather than a single awaited click. */
function setBtnIcon(el,name,loading){const cur=el.firstChild;if(!cur)return;el.replaceChild(loading?spin():ico(name),cur)}
function btn(o){
  o=o||{};
  const cls=['btn',o.variant==='primary'?'pri':o.variant==='danger'?'dng':'',o.sm?'sm':'',o.cls||''].filter(Boolean).join(' ');
  const kids=[];
  if(o.loading) kids.push(spin());
  else if(o.icon) kids.push(ico(o.icon));
  if(o.label!=null) kids.push(h('span',{text:o.label}));
  return h('button',{class:cls,type:o.type||'button',onclick:o.loading?null:o.onclick,disabled:o.disabled||o.loading,title:o.title},...kids);
}
/* Top-level nav items + sidebar/bottom-nav collapsed-state helpers */
const NAV=['overview','tunnels','bridges','history','events','logs','health','diagnose','settings'];
const navLabel=v=>t(v==='events'?'ev_tab':v);
const sideState=()=>{try{return localStorage.getItem('side')==='collapsed'?'collapsed':'open'}catch(e){return 'open'}};
async function doLogout(){try{await api('POST','/api/logout',{})}catch(e){}stopTimers();renderLogin()}
/* Refreshes the top bar's live status (role, up/down tunnel count) without a full re-render */
function updateTop(){
  const el=document.getElementById('tstat');if(!el||!S.ov) return;
  const ts=S.ov.tunnels||[];
  let up=0,pend=0,dn=0;
  for(const x of ts){const st=tunState(x);if(st==='active')up++;else if(st==='pending')pend++;else dn++}
  el.replaceChildren(...(ts.length?[
    up>0&&h('span',{class:'pill sm ok',text:up+' '+t('tb_up')}),
    pend>0&&h('span',{class:'pill sm warn',text:pend+' '+t('tb_pend')}),
    dn>0&&h('span',{class:'pill sm bad',text:dn+' '+t('tb_down')})
  ].filter(Boolean):[]));
}
/* ════ APP SHELL — sidebar + top bar + bottom nav, rebuilt on every navigation ════ */
function renderShell(){
  applyLang();
  const root=document.getElementById('app');root.replaceChildren();
  const go=v=>{S.view=v;renderShell()};
  const item=v=>h('button',{class:S.view===v?'on':'',title:navLabel(v),onclick:()=>go(v)},ico(v),h('span',{class:'lbl',text:navLabel(v)}));
  const light=document.documentElement.getAttribute('data-theme')==='light';
  const flipLang=()=>{S.lang=S.lang==='fa'?'en':'fa';localStorage.setItem('lang',S.lang);renderShell()};
  const foot=(ic,label,fn,cls)=>h('button',{class:'sfb'+(cls?' '+cls:''),title:label,onclick:fn},ico(ic),h('span',{class:'lbl',text:label}));
  const side=h('aside',{class:'side'},
    h('div',{class:'brand',dir:'ltr'},h('i',{class:'lmark','aria-hidden':'true'}),h('span',{class:'lbl'},h('b',{text:'Shadow'}),' Split')),
    h('nav',{class:'sidenav'},NAV.map(item)),
    h('div',{class:'sidefoot'},
      foot(light?'moon':'sun',light?t('th_dark'):t('th_light'),toggleTheme),
      foot('globe',S.lang==='fa'?'EN':'FA',flipLang),
      foot('out',t('logout'),doLogout,'dng'),
      h('button',{class:'collapse',title:t('side_collapse'),onclick:()=>{try{localStorage.setItem('side',sideState()==='open'?'collapsed':'open')}catch(e){}renderShell()}},ico('chev'))));
  const top=h('header',{class:'tb'},
    h('h1',{class:'pt',text:navLabel(S.view)}),
    h('span',{class:'tag',text:S.meta.role||'?'}),
    h('div',{class:'tstat',id:'tstat'}),
    h('div',{class:'sp'}));
  const more=()=>openModal([h('h3',{text:t('nav_more')}),
    h('div',{class:'stack'},['history','events','logs','health','diagnose'].map(v=>h('button',{class:'btn'+(S.view===v?' pri':''),onclick:()=>{closeModal();go(v)}},ico(v),h('span',{text:' '+navLabel(v)}))),
      h('button',{class:'btn',onclick:()=>{closeModal();toggleTheme()}},ico(light?'moon':'sun'),h('span',{text:' '+(light?t('th_dark'):t('th_light'))})),
      h('button',{class:'btn',onclick:()=>{closeModal();flipLang()}},ico('globe'),h('span',{text:' '+(S.lang==='fa'?'EN':'FA')})),
      h('button',{class:'btn dng',onclick:()=>{closeModal();doLogout()}},ico('out'),h('span',{text:' '+t('logout')}))),
    h('div',{class:'row'},h('button',{class:'btn',onclick:closeModal,text:t('close')}))]);
  const bnav=h('nav',{class:'bnav'},['overview','tunnels','bridges','settings'].map(item),
    h('button',{class:['history','events','logs','health','diagnose'].includes(S.view)?'on':'',onclick:more},ico('more'),h('span',{class:'lbl',text:t('nav_more')})));
  root.append(h('div',{class:'app'+(sideState()==='collapsed'?' collapsed':'')},side,h('div',{class:'mainc'},top,h('main',{class:'wrap v-'+S.view,id:'main'}))),bnav);
  stopTimers();updateTop();showView();
}
/* ════ ROUTER — dispatches S.view to the matching viewXxx() page renderer, mounts into #main ════ */
function showView(){
  const m=document.getElementById('main');if(!m) return;
  const viewChanged=(S.lastView!==S.view);
  S.lastView=S.view;
  if(S.noEnter){S.noEnter=0}else if(viewChanged){m.classList.remove('enter');void m.offsetWidth;m.classList.add('enter');
  clearTimeout(S.enterT);S.enterT=setTimeout(()=>m.classList.remove('enter'),260)}
  if(S.view==='history') return viewHistory(m);
  if(S.view==='logs') return viewLogs(m);
  if(S.view==='health') return viewHealth(m);
  if(S.view==='diagnose') return viewDiagnose(m);
  if(S.view==='settings') return viewSettings(m);
  // One refresh loop per view: callers (actions, edits, tabs) re-enter here, so
  // clear the previous interval first or every call would add another one.
  stopTimers();
  const tick=async()=>{
    if(document.hidden||S.modal||S.ticking) return;
    S.ticking=1;
    try{
      try{S.ov=await api('GET','/api/overview');S.lastTick=Date.now()}catch(e){return}
      updateTop();
      refreshPings(); if(S.view==='tunnels') refreshAgent();
      const fe=document.activeElement;
      if(fe&&m.contains(fe)&&/^(SELECT|INPUT|TEXTAREA)$/.test(fe.tagName)&&fe.type!=='checkbox') return;
      // Never swap the DOM under a pressed mouse/finger: the click would land on
      // a replaced button and never fire.
      if(S.press&&Date.now()-S.press<4000) return;
      if(S.hov&&Date.now()-S.hov<2500) return;   // reading a chart tooltip: do not redraw under the pointer
      const sy=window.scrollY; (S.view==='tunnels'?viewTunnels:S.view==='bridges'?viewBridges:S.view==='events'?viewEvents:viewOverview)(m); window.scrollTo(0,sy);
    }finally{S.ticking=0}
  };
  S._tick=tick;
  if(S.ov)(S.view==='tunnels'?viewTunnels:S.view==='bridges'?viewBridges:S.view==='events'?viewEvents:viewOverview)(m);   // paint at once from the last data; the tick refreshes it
  else m.replaceChildren(S.view==='tunnels'?skelTunnels():S.view==='events'?skelEvents():skelOverview());   // first load ever: nothing cached yet
  tick();S.timer=setInterval(tick,5000);
}
document.addEventListener('visibilitychange',()=>{if(!document.hidden&&S._tick&&S.meta&&Date.now()-(S.lastTick||0)>4000)S._tick()});
document.addEventListener('pointerdown',()=>{S.press=Date.now()},true);
document.addEventListener('pointerup',()=>{setTimeout(()=>{S.press=0},250)},true);
document.addEventListener('pointercancel',()=>{S.press=0},true);

/* ---------- overview ---------- */
/* ════════════════════════ CHARTS — hand-built SVG line charts, no canvas/no library ════════════════════════ */
let CHART_UID=0;
function smoothPath(pts){
  // Catmull-Rom spline through the points, emitted as cubic beziers, so the
  // sparkline reads as a soft curve with no sharp corners or peaks.
  if(pts.length<2) return '';
  if(pts.length===2) return 'M'+pts[0][0]+','+pts[0][1]+' L'+pts[1][0]+','+pts[1][1];
  const T=1/6;
  let d='M'+pts[0][0].toFixed(2)+','+pts[0][1].toFixed(2);
  for(let i=0;i<pts.length-1;i++){
    const p0=pts[i-1]||pts[i],p1=pts[i],p2=pts[i+1],p3=pts[i+2]||p2;
    const c1x=p1[0]+(p2[0]-p0[0])*T,c1y=p1[1]+(p2[1]-p0[1])*T;
    const c2x=p2[0]-(p3[0]-p1[0])*T,c2y=p2[1]-(p3[1]-p1[1])*T;
    d+=' C'+c1x.toFixed(2)+','+c1y.toFixed(2)+' '+c2x.toFixed(2)+','+c2y.toFixed(2)+' '+p2[0].toFixed(2)+','+p2[1].toFixed(2);
  }
  return d;
}
function miniChart0(vals,opts){
  opts=opts||{};
  const ns='http://www.w3.org/2000/svg',W=260,H=72,id='mc'+(++CHART_UID);
  const svg=document.createElementNS(ns,'svg');
  svg.setAttribute('viewBox',`0 0 ${W} ${H}`);svg.setAttribute('preserveAspectRatio','none');
  svg.setAttribute('class','mchart'+(opts.cls?(' '+opts.cls):''));
  const vv=((vals||[]).filter(v=>typeof v==='number'&&isFinite(v)));
  const defs=document.createElementNS(ns,'defs');
  const grad=document.createElementNS(ns,'linearGradient');grad.setAttribute('id',id);grad.setAttribute('x1','0');grad.setAttribute('y1','0');grad.setAttribute('x2','0');grad.setAttribute('y2','1');
  const s1=document.createElementNS(ns,'stop');s1.setAttribute('offset','0%');s1.setAttribute('class','gs1');
  const s2=document.createElementNS(ns,'stop');s2.setAttribute('offset','100%');s2.setAttribute('class','gs2');
  grad.append(s1,s2);defs.append(grad);svg.append(defs);
  if(vv.length<2){
    const fl=document.createElementNS(ns,'line');fl.setAttribute('x1','0');fl.setAttribute('y1',H-4);fl.setAttribute('x2',W);fl.setAttribute('y2',H-4);fl.setAttribute('class','mflat');svg.append(fl);
    return svg;
  }
  let max=1e-9,sum=0;for(const v of vv){if(v>max)max=v;sum+=v;}
  const n=vv.length,pad=5,span=H-pad*2,yof=v=>H-pad-(v/max)*span;
  const pts=vv.map((v,i)=>[(i/(n-1)*W),yof(v)]);
  const sp=smoothPath(pts);
  if(opts.fill!==false){const ap=document.createElementNS(ns,'path');ap.setAttribute('d',sp+' L'+W+','+H+' L0,'+H+' Z');ap.setAttribute('fill',`url(#${id})`);ap.setAttribute('class','marea');svg.append(ap)}
  const my=yof(sum/n);
  const bl=document.createElementNS(ns,'line');bl.setAttribute('x1','0');bl.setAttribute('y1',my.toFixed(2));bl.setAttribute('x2',W);bl.setAttribute('y2',my.toFixed(2));bl.setAttribute('class','mbase');svg.append(bl);
  const pa=document.createElementNS(ns,'path');pa.setAttribute('d',sp);pa.setAttribute('fill','none');pa.setAttribute('class','mline');svg.append(pa);
  return svg;
}
function miniChart(vals,opts){const svg=miniChart0(vals,opts);if((opts||{}).step)svg.dataset.step=opts.step;if((opts||{}).end)svg.dataset.end=opts.end;hoverChart(svg,[{vals:vals,fmt:(opts||{}).fmt}]);return svg}
function hoverChart(svg,series){
  const isn=v=>typeof v==='number'&&isFinite(v);
  const n=Math.max(...series.map(x=>(x.vals||[]).length));
  if(!(n>=2)) return;
  const ns='http://www.w3.org/2000/svg',W=svg.viewBox.baseVal.width,H=svg.viewBox.baseVal.height;
  const line=document.createElementNS(ns,'line');line.setAttribute('class','xhair');line.setAttribute('y1','0');line.setAttribute('y2',String(H));line.style.display='none';svg.append(line);
  let tip=document.getElementById('ctip');if(!tip){tip=h('div',{id:'ctip',class:'ctip'});document.body.append(tip)}
  svg.classList.add('hv');
  svg.addEventListener('pointermove',e=>{
    const r=svg.getBoundingClientRect(),x=Math.min(1,Math.max(0,(e.clientX-r.left)/Math.max(1,r.width))),i=Math.round(x*(n-1));
    const px=(i/(n-1)*W).toFixed(1);line.setAttribute('x1',px);line.setAttribute('x2',px);line.style.display='';
    const step=+svg.dataset.step||((S.ov&&S.ov.step)||5),ago=(n-1-i)*step,endT=+svg.dataset.end||0;
    const when=endT?new Date((endT-ago)*1000).toLocaleString([],{hour12:false,month:'short',day:'numeric',hour:'2-digit',minute:'2-digit'}):(ago?fmtD(ago)+' '+t('ago'):t('c_now'));
    tip.replaceChildren(h('div',{class:'tt',text:when}),...series.map(sr=>{const arr=sr.vals||[];const idx=arr.length===n?i:Math.round(i*(arr.length-1)/Math.max(1,n-1));const v=arr[idx];
      return h('div',{class:'tl'},sr.name?h('i',{class:'tdot '+(sr.cls||'')}):null,h('span',{text:(sr.name?sr.name+'  ':'')+(isn(v)?(sr.fmt?sr.fmt(v):Math.round(v*100)/100):'—')}))}));
    tip.style.display='block';
    const tw=tip.offsetWidth,th=tip.offsetHeight;
    tip.style.left=Math.max(8,Math.min(innerWidth-tw-8,e.clientX+14))+'px';
    tip.style.top=Math.max(8,Math.min(innerHeight-th-8,e.clientY+14))+'px';
    S.hov=Date.now();
  });
  svg.addEventListener('pointerleave',()=>{line.style.display='none';tip.style.display='none';S.hov=0});
}
/* Mean/last-value summary line under a mini chart */
function chartStats(vals,fmt){
  fmt=fmt||(v=>Math.round(v).toLocaleString());
  const vv=(vals||[]).filter(v=>typeof v==='number'&&isFinite(v));
  if(!vv.length) return h('div',{class:'cstats'},h('span',{text:t('cavg')+' —'}),h('span',{text:t('cpeak')+' —'}));
  const avg=vv.reduce((a,b)=>a+b,0)/vv.length,peak=Math.max(...vv);
  return h('div',{class:'cstats'},h('span',{text:t('cavg')+' '+fmt(avg)}),h('span',{text:t('cpeak')+' '+fmt(peak)}));
}
/* Small stat card with an inline mini chart (Overview grid) */
function statCard(label,val,sub,vals,cls,fmt){
  return h('div',{class:'card stat'},
    h('div',{class:'lbl',text:label}),
    h('div',{class:'big',text:val}),
    h('div',{class:'lbl sub',text:sub||' '}),
    h('div',{class:'chartwrap'},miniChart(vals,{cls})),
    chartStats(vals,fmt));
}
/* System-load card (Overview) */
function loadCard(sy,vals){
  const l=(Array.isArray(sy.load)&&sy.load.length===3)?sy.load:[0,0,0];
  const cores=Math.max(1,sy.cores||1);
  // load average is a queue length; relative to the core count it is a
  // utilisation: 1.0 on a 2-core box = 50% busy, >100% = work is queuing.
  const pct=Math.round(100*l[0]/cores);
  return h('div',{class:'card stat'},
    h('div',{class:'lbl',text:t('load')}),
    h('div',{class:'big',text:l[0].toFixed(2)}),
    h('div',{class:'lbl sub',text:'5m '+l[1].toFixed(2)+' · 15m '+l[2].toFixed(2)+' · '+cores+' '+t('cores')+' ('+pct+'%)'}),
    h('div',{class:'chartwrap'},miniChart(vals,{})),
    chartStats(vals,v=>v.toFixed(2)),
    h('div',{class:'lbl sub',text:t('uptime')+': '+fmtD(sy.uptime)}));
}
/* Network throughput card (Overview) */
function netBox(o){
  const sy=o.system||{},n=sy.net,nh=o.net_history||{};
  if(!n) return null;
  const peak=a=>{const v=(a||[]).filter(x=>typeof x==='number');return v.length?Math.max(...v):0};
  const avg=a=>{const v=(a||[]).filter(x=>typeof x==='number');return v.length?v.reduce((p,c)=>p+c,0)/v.length:0};
  return h('div',{class:'card netbox'},
    h('div',{class:'row subhead'},h('b',{class:'subtitle',text:t('net_title')}),h('div',{class:'sp'}),h('span',{class:'lbl',text:n.iface+' · '+t('net_whole')})),
    h('div',{class:'trow'},
      h('div',{class:'titem'},h('span',{class:'lbl up',text:'↑ '+t('upload')}),h('span',{class:'v',text:fmtR(n.tx)})),
      h('div',{class:'titem'},h('span',{class:'lbl dn',text:'↓ '+t('download')}),h('span',{class:'v',text:fmtR(n.rx)})),
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('net_peak')}),h('span',{class:'v sm',text:'↑ '+fmtR(peak(nh.tx))+'  ↓ '+fmtR(peak(nh.rx))})),
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('net_avg')}),h('span',{class:'v sm',text:'↑ '+fmtR(avg(nh.tx))+'  ↓ '+fmtR(avg(nh.rx))}))),
    h('div',{class:'chartwrap dual'},miniChart(nh.tx,{cls:'up'}),miniChart(nh.rx,{cls:'dn'})),
    h('div',{class:'trow sm'},
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('sent')+' · '+t('net_boot')}),h('span',{class:'v sm',text:fmtB(n.tx_total||0)})),
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('received')+' · '+t('net_boot')}),h('span',{class:'v sm',text:fmtB(n.rx_total||0)}))),
    h('div',{class:'hint',text:t('net_hint')}));
}
// A running service is only "active" once authenticated packets flow; before that it is "pending" (waiting for the other side).
/* Tunnel status classifier: active/pending/disconnected/failed (strict two-way check) */
function tunState(x){
  if(x.active!=='active') return x.active;
  const c=x.config||{}, now=S.ov.now, q=x.arq||{}, u=x.uplink||{};
  if(x.role==='client'&&c.uplink_mode==='split'&&Object.keys(u).length&&((u.uplink_connected||0)===0)) return 'disconnected';
  const tw=(x.last_twoway!=null)?x.last_twoway:x.last_established;
  const twFresh=!!(tw&&now-tw<120);
  const liveNow=(q.bytes_rx||0)>0||(q.rtt_samples||0)>0||((q.established||0)>0&&(q.bytes_tx||0)>0);
  const splitLive=(x.role==='client'&&c.uplink_mode==='split'&&(u.uplink_connected||0)>0&&(u.uplink_rtt_ms||0)>0);
  if(x.syn_stalled&&!twFresh&&!liveNow) return 'disconnected';
  if(twFresh||liveNow||splitLive) return 'active';
  return 'pending';
}
/* Small coloured status pill (.pill), used throughout */
function pill(a){
  const m={active:'ok',failed:'bad',disconnected:'bad',activating:'warn',pending:'warn',inactive:''};
  const cls=m[a]||'warn';
  return h('span',{class:'pill '+cls+(a==='active'?' beat':''),title:a==='pending'?t('pending_hint'):null},a==='active'&&h('i',{class:'hb'}),t(a));
}
/* ---------- dashboard building blocks (cards with icon header, big number, AVG/PEAK, area chart) ---------- */
/* ".pc" dashboard-card shell (icon + title + body), used on stat/tunnel-detail pages */
function pcard(ic,title,right,...kids){
  return h('div',{class:'pc'},h('div',{class:'pch'},ic&&ico(ic),h('span',{class:'pct',text:title}),h('span',{class:'grow'}),right||null),...kids);
}
/* Big-number stat tile with its own mini chart (tunnel detail page) */
function bigStat(ic,label,val,unit,sub,vals,fmt,cls){
  return h('div',{class:'pc stat2'},
    h('div',{class:'pch'},ico(ic),h('span',{class:'pct',text:label})),
    h('div',{class:'bigv'},h('span',{class:'n',text:val}),unit?h('span',{class:'u',text:unit}):null),
    h('div',{class:'lbl subl',text:sub||' '}),
    chartStats(vals,fmt),
    h('div',{class:'chartwrap'},miniChart(vals,{cls,fmt})));
}
/* Combined upload+download SVG chart (tunnel detail page) */
function dualChart(up,dn,ex){
  const ns='http://www.w3.org/2000/svg',W=600,H=170,id='dc'+(++CHART_UID);
  const svg=document.createElementNS(ns,'svg');
  svg.setAttribute('viewBox',`0 0 ${W} ${H}`);svg.setAttribute('preserveAspectRatio','none');svg.setAttribute('class','dchart');
  const clean=a=>(a||[]).filter(v=>typeof v==='number'&&isFinite(v));
  const A=clean(up),B=clean(dn),all=A.concat(B);
  const mkel=(tag,attrs)=>{const e=document.createElementNS(ns,tag);for(const k in attrs)e.setAttribute(k,attrs[k]);return e};
  if(Math.max(A.length,B.length)<2){svg.append(mkel('line',{x1:0,y1:H-6,x2:W,y2:H-6,class:'mflat'}));return svg}
  const max=Math.max(...all,1e-9),pad=8,yof=v=>H-pad-(v/max)*(H-pad*2);
  const defs=mkel('defs',{});
  for(const c of ['up','dn']){const g=mkel('linearGradient',{id:id+c,x1:0,y1:0,x2:0,y2:1});g.append(mkel('stop',{offset:'0%',class:c+'1'}),mkel('stop',{offset:'100%',class:c+'2'}));defs.append(g)}
  svg.append(defs);
  const draw=(vals,c)=>{if(vals.length<2)return;const n=vals.length,pts=vals.map((v,i)=>[i/(n-1)*W,yof(v)]),sp=smoothPath(pts);
    svg.append(mkel('path',{d:sp+' L'+W+','+H+' L0,'+H+' Z',fill:`url(#${id+c})`,class:'darea'}),mkel('path',{d:sp,class:'dline '+c,fill:'none'}))};
  for(let i=1;i<4;i++)svg.append(mkel('line',{x1:0,x2:W,y1:(H*i/4).toFixed(1),y2:(H*i/4).toFixed(1),class:'dgrid'}));
  draw(A,'up');draw(B,'dn');
  const avg=all.reduce((p,c)=>p+c,0)/all.length;svg.append(mkel('line',{x1:0,x2:W,y1:yof(avg).toFixed(1),y2:yof(avg).toFixed(1),class:'dbase'}));
  if(ex&&ex.step)svg.dataset.step=ex.step;if(ex&&ex.end)svg.dataset.end=ex.end;
  hoverChart(svg,[{vals:up,name:t('upload'),fmt:fmtR,cls:'up'},{vals:dn,name:t('download'),fmt:fmtR,cls:'dn'}]);
  return svg;
}
function avgOf(a){const v=(a||[]).filter(x=>typeof x==='number'&&isFinite(x));return v.length?v.reduce((p,c)=>p+c,0)/v.length:0}
/* Upload/download speed card (tunnel detail page) */
function speedCard(title,note,upNow,dnNow,upH,dnH,sent,recv,hint){
  const cell=(l,v)=>h('div',{class:'fcell'},h('span',{class:'lbl',text:l}),h('b',{text:v}));
  return h('div',{class:'pc speedc'},
    h('div',{class:'pch'},ico('net'),h('span',{class:'pct',text:title}),h('span',{class:'grow'}),
      h('span',{class:'rt up'},h('i',{class:'sw up'}),h('span',{class:'lbl',text:t('upload')}),h('b',{text:upNow})),
      h('span',{class:'rt dn'},h('i',{class:'sw dn'}),h('span',{class:'lbl',text:t('download')}),h('b',{text:dnNow}))),
    note?h('div',{class:'lbl',text:note}):null,
    h('div',{class:'chartwrap wide'},dualChart(upH,dnH)),
    h('div',{class:'frow'},cell(t('sent'),sent),cell(t('received'),recv),cell(t('avg_win'),'↑ '+fmtR(avgOf(upH))+'  ↓ '+fmtR(avgOf(dnH)))),
    hint?h('div',{class:'hint',text:hint}):null);
}
/* Navigates to one tunnel's detail page */
function openTunnel(name){S.tun=name;S.view='tunnels';renderShell()}
/* Tunnel list card (Overview) */
function tunList(o){
  const rows=o.tunnels.map(x=>h('button',{class:'trw',onclick:()=>openTunnel(x.name)},
    h('i',{class:'dot '+({active:'ok',pending:'warn'}[tunState(x)]||'bad')}),
    h('span',{class:'nm'},h('b',{text:x.name}),h('span',{class:'lbl',text:t(x.role)+' · '+(x.active==='active'?fmtD(x.uptime):t(x.active))+(tunState(x)==='pending'?' · '+t('pending'):'')+(x.uptime24!=null?' · 24h '+x.uptime24+'%':'')})),
    h('span',{class:'grow'}),
    h('span',{class:'rates'},h('span',{class:'up'},h('i',{class:'sw up'}),'↑ '+fmtR(x.tx)),h('span',{class:'dn'},h('i',{class:'sw dn'}),'↓ '+fmtR(x.rx)))));
  return pcard('tunnels',t('tunnels'),h('button',{class:'btn sm',onclick:()=>{S.view='tunnels';renderShell()},text:t('open_all')}),
    rows.length?h('div',{class:'tlist'},rows):h('div',{class:'hint',text:t('no_tunnels')}));
}
/* ---- Skeleton loaders: shimmering placeholders shown while a page's first (or
   range-changing) fetch is in flight — not on the quiet 3s/60s background refresh. ---- */
function skel(cls){return h('div',{class:'pc skel'+(cls?' '+cls:'')})}
function skelOverview(){return h('div',{class:'stack'},
  h('div',{class:'statgrid'},skel(),skel(),skel(),skel()),
  h('div',{class:'duo'},skel('tall'),skel('tall')))}
function skelHistory(){return h('div',{class:'stack'},
  h('div',{class:'row'},h('div',{class:'skel skelchip'}),h('span',{class:'grow'}),h('div',{class:'skel skelchip'})),
  h('div',{class:'statgrid'},skel(),skel(),skel(),skel()),
  skel('tall'),
  h('div',{class:'duo'},skel('tall'),skel()),
  h('div',{class:'duo'},skel(),skel()))}
function skelTunnels(){return h('div',{class:'stack'},
  h('div',{class:'row'},h('div',{class:'skel skelchip'}),h('span',{class:'grow'}),h('div',{class:'skel skelchip'})),
  h('div',{class:'duo'},skel('tall'),skel('tall')))}
function skelEvents(){return h('div',{class:'stack'},
  h('div',{class:'row'},h('div',{class:'skel skelchip'}),h('div',{class:'skel skelchip'}),h('span',{class:'grow'})),
  skel(),skel())}
function skelLogs(){return h('div',{class:'stack'},h('div',{class:'row'},
  h('div',{class:'skel skelchip'}),h('div',{class:'skel skelchip'}),h('span',{class:'grow'}),h('div',{class:'skel skelchip'})),
  skel('tall'))}
function skelSettings(){return h('div',{class:'stack'},
  h('div',{class:'row'},h('div',{class:'skel skelchip'}),h('div',{class:'skel skelchip'}),h('div',{class:'skel skelchip'})),
  skel('tall'))}
/* ════════════════════════ OVERVIEW PAGE ════════════════════════ */
function viewOverview(m){
  const o=S.ov,sy=o.system||{},sh=o.sys_history||{},jh=o.journal||{},n=sy.net,nh=o.net_history||{};
  const pctv=(a,b)=>b?Math.round(100*a/b):null;
  const l=(Array.isArray(sy.load)&&sy.load.length===3)?sy.load:[0,0,0],cores=Math.max(1,sy.cores||1);
  fill(m,
    !o.monitor_up&&h('div',{class:'banner',text:t('monitor_down')}),
    (o.monitor_up&&jh.error)&&h('div',{class:'banner',text:t('journal_err')+' '+jh.error}),
    h('div',{class:'statgrid'},
      bigStat('cpu',t('cpu'),String(sy.cpu??0),'%','',sh.cpu,v=>v.toFixed(0)+'%'),
      bigStat('ram',t('mem'),sy.mem_total?String(pctv(sy.mem_used,sy.mem_total)):'-','%',fmtB(sy.mem_used)+' / '+fmtB(sy.mem_total),sh.mem,v=>v.toFixed(0)+'%'),
      bigStat('disk',t('disk'),sy.disk_total?String(pctv(sy.disk_used,sy.disk_total)):'-','%',fmtB(sy.disk_used)+' / '+fmtB(sy.disk_total),null,v=>v.toFixed(0)+'%'),
      bigStat('health',t('load'),l[0].toFixed(2),'','5m '+l[1].toFixed(2)+' · 15m '+l[2].toFixed(2)+' · '+cores+' '+t('cores')+' ('+Math.round(100*l[0]/cores)+'%)',sh.load,v=>v.toFixed(2))),
    h('div',{class:'duo'},
      n?speedCard(t('net_title'),n.iface+' · '+t('net_whole'),fmtR(n.tx),fmtR(n.rx),nh.tx,nh.rx,fmtB(n.tx_total||0),fmtB(n.rx_total||0),t('net_hint')):h('div',{class:'pc'}),
      tunList(o)),
    bridgeOverview(o),
    uplinkOverview(o));
}
/* ════ HISTORY PAGE — includes the 1h/24h/7d range selector
      (extend here + server HISTORY_RANGES for 6h/12h/72h) ════ */
async function viewHistory(m){
  if(!S.ov){try{S.ov=await api('GET','/api/overview')}catch(e){}}
  const names=(S.ov?S.ov.tunnels:[]).map(x=>x.name);
  if(!names.length){m.replaceChildren(h('div',{class:'pc',text:t('no_tunnels')}));return}
  if(!names.includes(S.tun))S.tun=names[0];
  S.hrange=S.hrange||'24h';
  stopTimers();
  m.replaceChildren(skelHistory());   // this call is always a fresh entry (first load or a tunnel/range switch), never the quiet 60s re-draw below
  const draw=async()=>{
    if(S.view!=='history'||S.modal||(S.hov&&Date.now()-S.hov<2500)) return;
    let d;try{d=await api('GET','/api/history?name='+encodeURIComponent(S.tun)+'&range='+S.hrange)}catch(e){if(!e.handled)toast(e.message,1);return}
    const sr=d.series,okN=a=>(a||[]).filter(v=>typeof v==='number').length;
    const avg=a=>{const v=(a||[]).filter(x=>typeof x==='number');return v.length?v.reduce((p,c)=>p+c,0)/v.length:null};
    const pct=v=>v==null?'—':String(v);
    const sel=h('div',{class:'seg'},names.map(n=>h('button',{class:n===S.tun?'on':'',onclick:()=>{S.tun=n;viewHistory(m)}},h('span',{text:n}))));
    const rng=h('div',{class:'seg'},['1h','6h','12h','24h','72h','7d'].map(k=>h('button',{class:k===S.hrange?'on':'',onclick:()=>{S.hrange=k;viewHistory(m)},text:t('h_r_'+k)})));
    const bar=h('div',{class:'abar'},d.bar.map(c=>h('i',{class:'ab '+c})));
    const fmtT2=ts=>new Date(ts*1000).toLocaleString([],{hour12:false,month:'short',day:'numeric',hour:'2-digit',minute:'2-digit'});
    const ex={step:d.step,end:d.bar_to};
    const chartCard=(ic,title,val,vals,fmt,cls)=>h('div',{class:'pc stat2'},h('div',{class:'pch'},ico(ic),h('span',{class:'pct',text:title}),h('span',{class:'grow'}),h('b',{text:val})),
      h('div',{class:'chartwrap hist'},miniChart(vals,{cls,fmt,step:d.step,end:d.bar_to})),chartStats(vals,fmt));
    const rows=d.incidents.map(i=>h('div',{class:'irow'},
      h('span',{class:'ic'},h('i',{class:'dot '+(i.ongoing?'bad':'ok')}),h('b',{text:fmtT2(i.start)})),
      h('span',{class:'idur',text:fmtD(i.duration)+(i.ongoing?' · '+t('h_ongoing'):'')}),
      h('span',{class:'icause lbl',text:t('hc_'+i.cause)})));
    const upv=d.uptime;
    const cov=(v,c)=>c<95?h('div',{class:'lbl',text:t('h_cov').replace('%s',String(c))}):null;
    m.replaceChildren(
      h('div',{class:'toolbar tsel'},sel,h('span',{class:'grow'}),rng),
      h('div',{class:'statgrid'},
        h('div',{class:'pc stat2'},h('div',{class:'pch'},ico('clock'),h('span',{class:'pct',text:t('h_up24')})),h('div',{class:'bigv'},h('span',{class:'n',text:pct(upv['24h'])}),h('span',{class:'u',text:'%'})),cov(0,upv['24h_coverage'])||h('div',{class:'lbl',text:' '})),
        h('div',{class:'pc stat2'},h('div',{class:'pch'},ico('clock'),h('span',{class:'pct',text:t('h_up7')})),h('div',{class:'bigv'},h('span',{class:'n',text:pct(upv['7d'])}),h('span',{class:'u',text:'%'})),cov(0,upv['7d_coverage'])||h('div',{class:'lbl',text:' '})),
        h('div',{class:'pc stat2'},h('div',{class:'pch'},ico('net'),h('span',{class:'pct',text:t('h_latency')})),h('div',{class:'bigv'},h('span',{class:'n',text:avg(sr.rtt)==null?'—':String(Math.round(avg(sr.rtt)))}),h('span',{class:'u',text:'ms'})),h('div',{class:'lbl',text:t('cavg')})),
        h('div',{class:'pc stat2'},h('div',{class:'pch'},ico('restart'),h('span',{class:'pct',text:t('h_incidents')})),h('div',{class:'bigv'},h('span',{class:'n',text:String(d.incidents.length)})),h('div',{class:'lbl',text:t('h_inc_title')}))),
      h('div',{class:'pc availc'},h('div',{class:'pch'},ico('history'),h('span',{class:'pct',text:t('h_avail')}),h('span',{class:'grow'}),
          h('span',{class:'legend'},['up','down','part','none'].map(k=>h('span',{class:'lg'},h('i',{class:'ab '+k}),h('span',{text:t('h_l_'+k)}))))),
        bar,h('div',{class:'frow2'},h('span',{class:'lbl',text:fmtT2(d.bar_from)}),h('span',{class:'lbl',text:fmtT2(d.bar_to)}))),
      h('div',{class:'duo'},
        h('div',{class:'pc speedc'},h('div',{class:'pch'},ico('net'),h('span',{class:'pct',text:t('h_traffic')})),
          h('div',{class:'chartwrap wide'},dualChart(sr.tx,sr.rx,ex)),
          h('div',{class:'frow'},h('div',{class:'fcell'},h('span',{class:'lbl',text:t('cavg')+' ↑'}),h('b',{text:fmtR(avg(sr.tx)||0)})),h('div',{class:'fcell'},h('span',{class:'lbl',text:t('cavg')+' ↓'}),h('b',{text:fmtR(avg(sr.rx)||0)})),h('div',{class:'fcell'},h('span',{class:'lbl',text:t('cpeak')+' ↓'}),h('b',{text:fmtR(Math.max(0,...(sr.rx||[]).filter(v=>typeof v==='number')))})))),
        chartCard('net',t('h_latency'),avg(sr.rtt)==null?'—':Math.round(avg(sr.rtt))+' ms',sr.rtt,v=>Math.round(v)+' ms','')),
      h('div',{class:'duo'},
        chartCard('restart',t('h_retx'),avg(sr.retx)==null?'—':avg(sr.retx).toFixed(1)+'%',sr.retx,v=>v.toFixed(1)+'%','grn'),
        chartCard('tunnels',t('h_sess'),String(Math.max(0,...(sr.conns||[]).filter(v=>typeof v==='number'))),sr.conns,v=>String(Math.round(v)),'grn')),
      h('div',{class:'pc'},h('div',{class:'pch'},ico('events'),h('span',{class:'pct',text:t('h_inc_title')})),
        rows.length?h('div',{class:'ilist'},h('div',{class:'irow head'},h('span',{text:t('h_start')}),h('span',{text:t('h_duration')}),h('span',{text:t('h_cause')})),rows):h('div',{class:'hint',text:okN(sr.t)?t('h_none'):t('h_nodata')})));
  };
  await draw();
  S.timer=setInterval(draw,60000);
}
/* ════════════════════════ EVENTS PAGE ════════════════════════ */
function viewEvents(m){
  const F=S.evf=S.evf||{level:'',inst:'',q:''};
  const doClear=async()=>{if(!confirm(t('clear_events_confirm')))return;try{await api('POST','/api/events/clear',{});S.ov.events=[];S.evAll=[];showView();toast(t('saved'))}catch(e){if(!e.handled)toast(e.message,1)}};
  const all=()=>S.evAll||S.ov.events||[];
  const sel=(key,opts)=>{const i=h('select',{},opts.map(o=>h('option',{value:o[0],text:o[1]})));i.value=F[key];i.addEventListener('change',()=>{F[key]=i.value;draw()});return i};
  const names=[...new Set(all().map(e=>e.inst).filter(Boolean))];
  const lv=sel('level',[['',t('ef_all')],['error',t('ef_error')],['warn',t('ef_warn')],['info',t('ef_info')]]);
  const tn=sel('inst',[['',t('ef_tunnel')]].concat(names.map(n=>[n,n])));
  const q=h('input',{placeholder:t('ef_search'),value:F.q,autocomplete:'off','aria-label':t('ef_search')});q.addEventListener('input',()=>{F.q=q.value;draw()});
  const body=h('div',{class:'evbody',id:'evl'}),cnt=h('span',{class:'lbl'});
  const rows=()=>all().filter(e=>(!F.level||e.level===F.level)&&(!F.inst||e.inst===F.inst)&&(!F.q||(e.msg||'').toLowerCase().includes(F.q.toLowerCase())));
  function draw(){const r=rows();cnt.textContent=tf('ef_count',r.length,all().length);body.replaceChildren(...(r.length?[].concat(evList(r,500)):[h('div',{class:'lbl',text:t('ef_empty')})]))}
  fill(m,
    h('div',{class:'row'},h('h2',{class:'pgtitle',text:t('events')}),h('div',{class:'sp'}),
      h('button',{class:'btn sm',onclick:()=>{const r=rows();saveFile('shadow-events-'+new Date().toISOString().slice(0,10)+'.csv',evCsv(r),'text/csv')},text:t('ef_csv')}),
      h('button',{class:'btn sm',onclick:doClear,text:t('clear_events')})),
    h('div',{class:'card'},h('div',{class:'evf'},lv,tn,q,cnt),body));
  draw();
  if(!S.evAt||Date.now()-S.evAt>15000){S.evAt=Date.now();api('GET','/api/events').then(r=>{S.evAll=r.events||[];if(document.getElementById('evl'))draw()}).catch(()=>{})}
}
/* Shared event-row list renderer (Events page + tunnel detail's recent events) */
function evList(evs,max){
  if(!evs||!evs.length) return h('div',{class:'lbl',text:t('none')});
  return evs.slice().reverse().slice(0,max||25).map(e=>h('div',{class:'ev '+e.level},h('time',{class:'mono',text:fmtT(e.ts)}),h('span',{class:'tag',text:e.inst}),h('span',{class:'m mono',text:e.msg})));
}
/* Lightweight host-reachability ping cache (tunnel detail page) */
let PING={},PINGAT={};
function refreshPings(){
  if(S.view!=='tunnels'||!S.tun) return;
  const now=Date.now(), nm=S.tun;
  if(now-(PINGAT[nm]||0)<15000) return;
  PINGAT[nm]=now;
  api('GET','/api/tunnels/'+encodeURIComponent(nm)+'/ping').then(r=>{PING[nm]=r}).catch(()=>{PING[nm]={err:true}});
}
/* Connection/link-status box (tunnel detail page) */
function linkBox(x){
  const pg=PING[x.name],now=S.ov.now,hs=x.last_established;
  const c=x.config||{}, u=x.uplink||{}, q=x.arq||{};
  const tw=(x.last_twoway!=null)?x.last_twoway:hs;
  const chip=(c,txt)=>h('span',{class:'pill sm '+c,text:txt});
  if(!pg) return h('div',{class:'linkbox'},chip('warn',t('link_check')));
  const splitDown=(x.role==='client'&&c.uplink_mode==='split'&&Object.keys(u).length&&((u.uplink_connected||0)===0));
  const live=!splitDown&&!x.syn_stalled&&((tw&&now-tw<90)||(q.bytes_rx||0)>0||(q.rtt_samples||0)>0||((q.established||0)>0&&(q.bytes_tx||0)>0));
  const hostUp=pg.ping_ms!=null||pg.tcp_ms!=null;
  const parts=[chip(live?'ok':(hostUp?'warn':'bad'), live?t('link_ok'):(hostUp?t('link_host_only'):t('link_down')))];
  {const c=chip(pg.ping_ms!=null?'ok':'warn',t('host_ping')+' '+(pg.ping_ms!=null?pg.ping_ms+' ms':'—'));c.title=t('host_ping_hint');parts.push(c)}
  if(pg.tcp_ms!=null) parts.push(chip('','tcp '+pg.tcp_ms+' ms'));
  parts.push(chip(tw&&now-tw<90?'ok':'warn',tw?t('hs')+' '+fmtD(now-tw)+' '+t('ago'):t('no_hs')));
  if(pg.peer_panel){const pp=pg.peer_panel;const via=pp.via?(pp.via==='direct'?'':' · '+(pp.via.indexOf('tunnel')===0?t('via_tunnel'):t('via_proxy'))):'';parts.push(chip(pp.ok?'dim':'bad',t('peer_panel')+(pp.ok?(pp.pulled?' · '+t('peer_pulls'):' '+pp.ms+' ms'+via):' ✕')));}
  return h('div',{class:'linkbox'},parts);
}
/* Traffic box (tunnel detail page) */
function trafficBox(x){
  const hs=x.history||{},nt=x.net_totals||{};
  // Only the core's own per-tunnel counters are shown. With no core data the
  // numbers are unknown (not zero, and never the whole server's traffic).
  const known=x.traffic_src&&x.traffic_src!=='none';
  const sp=v=>known?fmtR(v):'—';
  return h('div',{class:'subcard'},
    h('div',{class:'row subhead'},h('b',{class:'subtitle',text:t('traffic')}),h('div',{class:'sp'}),h('span',{class:'lbl',text:known?t('tun_payload'):t('nocore')})),
    h('div',{class:'trow'},
      h('div',{class:'titem'},h('span',{class:'lbl up',text:'↑ '+t('upload')}),h('span',{class:'v',text:sp(x.tx)})),
      h('div',{class:'titem'},h('span',{class:'lbl dn',text:'↓ '+t('download')}),h('span',{class:'v',text:sp(x.rx)}))),
    h('div',{class:'lbl ospeed',text:t('overall_label')}),
    h('div',{class:'chartwrap dual'},miniChart(hs.tx,{cls:'up'}),miniChart(hs.rx,{cls:'dn'})),
    h('div',{class:'trow sm'},
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('sent')}),h('span',{class:'v sm',text:fmtB(nt.tx||0)})),
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('received')}),h('span',{class:'v sm',text:fmtB(nt.rx||0)}))));
}
/* Connection card (tunnel detail page) */
function connBox(x){
  const hs=x.history||{};
  const known=x.traffic_src&&x.traffic_src!=='none';
  return h('div',{class:'subcard'},
    h('div',{class:'row subhead'},h('b',{class:'subtitle',text:t('conn_stats')}),h('div',{class:'sp'}),h('span',{class:'lbl',text:known?t('tun_payload'):t('nocore')})),
    h('div',{class:'row'},h('div',{class:'big',text:known||x.role!=='client'?String(x.conns??0):'—'}),h('span',{class:'lbl',text:t('tun_sessions')}),x.role==='client'&&x.socks_conns!=null&&h('span',{class:'tag',title:t('conn_local'),text:t('conn_local')+' '+x.socks_conns})),
    h('div',{class:'chartwrap'},miniChart(hs.conns,{cls:'grn'})),
    chartStats(hs.conns));
}
/* ════════════════════════ SMART AGENT (Tunnels > per-tunnel agent) ════════════════════════ */
let AGENT_AT=0;
function refreshAgent(force){
  const now=Date.now();
  if(!force&&now-AGENT_AT<10000) return;
  AGENT_AT=now;
  api('GET','/api/agent').then(r=>{S.agent=r}).catch(()=>{});
}
const AGENT_PILL={healthy:'ok',stable:'ok',jitter:'warn',packet_loss:'warn',verifying:'warn',settling:'dim',idle:'dim',no_metrics:'dim',
  restart_loop:'bad',uplink_stall:'warn',reordering:'warn',icmp_throttle:'warn',peer_unresponsive:'bad',service_down:'bad',resource_pressure:'bad',off:'dim',not_applicable:'dim',observe_only:'warn',paused:'dim'};
/* Saves agent settings (enabled/strategy/cpu_limit), pushed to the paired panel */
function agentSet(name,body){
  return api('POST','/api/agent/'+name,body).then(r=>{
    const sy=(r.sync||{}).state;
    toast(sy==='synced'?t('ag_saved_synced'):sy==='unpaired'?t('ag_saved_local'):t('ag_saved_unsynced')+(r.sync&&r.sync.error?': '+r.sync.error:''),sy==='failed'||sy==='conflict');
    AGENT_AT=0;refreshAgent(true);
  }).catch(e=>{if(!e.handled)toast(e.message,1)});
}
/* Agent decision-log modal */
function agentLogModal(name){
  const a=((S.agent||{}).tunnels||{})[name]||{};
  const rows=(a.log||[]).slice().reverse();
  openModal([h('h3',{text:t('ag_log')+': '+name}),
    rows.length?h('div',{class:'aglog'},rows.map(e=>h('div',{class:'ev'},h('time',{class:'mono',text:fmtT(e.ts)}),h('span',{class:'tag',text:t('c_'+e.kind)||e.kind}),h('span',{class:'m',text:e.msg})))):h('div',{class:'lbl',text:t('none')}),
    h('div',{class:'row'},h('button',{class:'btn',onclick:closeModal,text:t('close')}))]);
}
/* Agent card UI (tunnel detail page) */
function agentBox(x){
  const all=S.agent||{},a=(all.tunnels||{})[x.name];
  const hs=x.history||{},q=x.arq||{};
  const pct=v=>v==null?'—':v.toFixed(1)+'%',ms=v=>v==null?'—':Math.round(v)+' ms';
  const metrics=h('div',{class:'trow'},
    h('div',{class:'titem'},h('span',{class:'lbl',text:t('ag_retx')}),h('span',{class:'v',text:pct(q.retx_pct)})),
    h('div',{class:'titem'},h('span',{class:'lbl',text:'RTT'}),h('span',{class:'v',text:ms(q.srtt_ms)})),
    h('div',{class:'titem'},h('span',{class:'lbl',text:t('ag_jitter')}),h('span',{class:'v',text:ms(q.rttvar_ms)})),
    (q.rx_data>0)&&h('div',{class:'titem'},h('span',{class:'lbl',text:t('ag_reorder')}),h('span',{class:'v',text:pct(100*(q.dup_rx||0)/q.rx_data)+(q.reorder_absorbed?' · '+q.reorder_absorbed+' '+t('ag_absorbed'):'')})),
    h('div',{class:'titem'},h('span',{class:'lbl',text:t('ag_gaveup')}),h('span',{class:'v',text:q.gave_up==null?'—':String(q.gave_up)})));
  const head=h('div',{class:'row subhead'},h('b',{class:'subtitle',text:t('ag_title')}),h('div',{class:'sp'}));
  if(!a){
    return h('div',{class:'subcard agent'},head,h('div',{class:'lbl',text:t('running')}),metrics);
  }
  const st=a.settings||{},ss=a.state||{},sy=ss.sync||{},cond=st.enabled?(ss.condition||'no_metrics'):'off';
  const sw=h('input',{type:'checkbox'});sw.checked=!!st.enabled;
  sw.addEventListener('change',()=>agentSet(x.name,{enabled:sw.checked}));
  const strat=h('select',{class:'sm'},(all.strategies||['balanced']).map(k=>h('option',{value:k,text:t('st_'+k)})));strat.value=st.strategy||'balanced';
  strat.addEventListener('change',()=>agentSet(x.name,{strategy:strat.value}));
  const syncCls={synced:'ok',queued:'warn',failed:'bad',conflict:'bad',unpaired:'dim'}[sy.state]||'dim';
  head.append(h('label',{class:'agsw'},sw,h('span',{text:t('ag_on')})));
  const c=x.config||{},tun=ss.tuning||{rto_min_ms:c.rto_min_ms,max_retries:c.max_retries,reorder_tolerance_ms:c.reorder_tolerance_ms},base=ss.baseline||{};
  const rt=v=>v||0,sameT=base.rto_min_ms===tun.rto_min_ms&&base.max_retries===tun.max_retries&&rt(base.reorder_tolerance_ms)===rt(tun.reorder_tolerance_ms);
  const tuningTxt=tun.rto_min_ms?`rto_min_ms ${tun.rto_min_ms} · max_retries ${tun.max_retries} · reorder_tolerance_ms ${rt(tun.reorder_tolerance_ms)}`+(base.rto_min_ms&&!sameT?`  (${t('ag_base')}: ${base.rto_min_ms} / ${base.max_retries} / ${rt(base.reorder_tolerance_ms)})`:''):'—';
  return h('div',{class:'subcard agent'},head,
    h('div',{class:'row agrow'},
      h('span',{class:'pill sm '+(AGENT_PILL[cond]||'dim'),text:t('c_'+cond)}),
      st.enabled&&h('span',{class:'pill sm '+syncCls,title:sy.error||'',text:t('sy_'+(sy.state||'pending'))}),
      h('span',{class:'lbl',text:t('ag_dir')+': '+(x.role==='client'?t('ag_up'):t('ag_down'))})),
    st.enabled&&ss.explanation&&h('div',{class:'hint agexp',text:ss.explanation}),
    !all.live_ok&&(a.transport!=='tcp')&&h('div',{class:'hint warnt',text:t('ag_need_core')}),
    metrics,
    h('div',{class:'lbl ospeed',text:t('ag_retx_hist')}),
    h('div',{class:'chartwrap'},miniChart(hs.retx,{cls:'up'})),
    h('div',{class:'lbl'},t('ag_now')+': ',h('bdi',{class:'mono',dir:'ltr',text:tuningTxt})),
    h('div',{class:'row acts'},
      h('span',{class:'lbl',text:t('ag_strategy')}),strat,
      h('div',{class:'sp'}),
      h('button',{class:'btn sm',onclick:()=>agentLogModal(x.name),text:t('ag_log')}),
      h('button',{class:'btn sm',onclick:async()=>{if(!confirm(t('ag_reset_confirm')))return;try{await api('POST','/api/agent/'+x.name+'/reset',{});toast(t('saved'));AGENT_AT=0;refreshAgent(true)}catch(e){if(!e.handled)toast(e.message,1)}},text:t('ag_reset')})));
}
/* Tunnel-card builder — compact (list/overview) and full (detail page) variants */
function tc(x,full){
  const c=x.config||{},l5=x.log5||{info:0,warn:0,error:0};
  const kv=(k,v)=>h('div',{},h('span',{class:'lbl',text:k}),h('span',{class:'v',text:v}));
  const noCore=x.active==='active'&&S.ov.monitor_up&&!x.arq;
  const head=h('div',{class:'row'},h('b',{text:x.name}),h('span',{class:'tag',text:t(x.role)}),h('div',{class:'sp'}),noCore&&h('span',{class:'pill sm warn',title:t('nocore_hint'),text:t('nocore')}),pill(tunState(x)));
  const addr=h('div',{class:'lbl mono addr',text:`${c.real_ip||'?'} ⇄ ${c.peer_real_ip||'?'}  ·  ${(c.transport||'spoof')==='tcp'?'TCP':'UDP '+(c.data_port||'?')+' · ICMP '+(c.icmp_id??'?')}`});
  if(!full){
    return h('div',{class:'card tcard compact'},head,addr,
      h('div',{class:'kv mini'},
        kv(t('uptime'),fmtD(x.uptime)),
        kv(t('rx')+'/'+t('tx'),fmtR(x.rx)+' / '+fmtR(x.tx)),
        kv(t('last_est'),x.last_established?fmtD(S.ov.now-x.last_established)+' '+t('ago'):t('never')),
        kv(t('conns'),x.conns??0)),
      x.listening===false&&x.active==='active'&&h('div',{class:'pill bad sm',text:t('not_listening')}),
      h('div',{class:'row'},h('button',{class:'btn sm',onclick:()=>{S.view='tunnels';renderShell()},text:t('tunnels')})));
  }
  const busy=(S.pending||{})[x.name];
  const acts=[
    h('button',{class:'btn sm',disabled:!!busy,onclick:()=>act(x.name,x.active==='active'?'restart':'start'),text:busy&&busy!=='stop'?t('working'):(x.active==='active'?t('restart'):t('start'))}),
    x.active==='active'&&h('button',{class:'btn sm',disabled:!!busy,onclick:()=>act(x.name,'stop'),text:busy==='stop'?t('working'):t('stop')}),
    h('button',{class:'btn sm',onclick:()=>{S.logs.name=x.name;S.view='logs';renderShell()},text:t('logs')}),
    h('button',{class:'btn sm',onclick:()=>formModal('edit',x),text:t('edit')}),
    h('button',{class:'btn sm',onclick:()=>linkModal(x),text:t('link')}),
    h('button',{class:'btn sm',onclick:()=>keyModal(x),text:t('key')}),
    h('button',{class:'btn sm',onclick:()=>testModal(x),text:t('test')}),
    x.name!=='main'&&h('button',{class:'btn sm dng',onclick:()=>del(x),text:t('del')})];
  return h('div',{class:'card tcard full'},
    head,addr,linkBox(x),
    h('div',{class:'kv'},
      kv(t('uptime'),fmtD(x.uptime)),kv(t('restarts'),x.restarts),
      kv(t('cpu'),(x.cpu??0)+'%'),kv(t('rss'),fmtB(x.rss)),
      x.role==='client'?h('div',{},h('span',{class:'lbl',text:'SOCKS5'}),h('span',{class:'v'},'127.0.0.1:'+(c.socks5_port||'?'),h('button',{class:'btn xs',title:t('socks_edit'),onclick:()=>socksModal(x),text:'✎'}))):kv(t('f_tun'),c.tunnel_count),
      kv('log 5m',`${l5.info} / ${l5.warn} / ${l5.error}`)),
    x.listening===false&&x.active==='active'&&h('div',{class:'pill bad sm',text:t('not_listening')}),
    h('div',{class:'subgrid'},trafficBox(x),connBox(x),agentBox(x)),
    h('div',{class:'row acts'},acts));
}
/* Tunnel action: start/stop/restart */
async function act(name,a){
  S.pending=S.pending||{};
  if(S.pending[name]) return;
  S.pending[name]=a;showView();
  try{
    const r=await api('POST',`/api/tunnels/${name}/${a}`);
    toast(t('act_'+a+'_ok').replace('%s',name)+(r.active?' ('+t(r.active)+')':''));
  }catch(e){if(!e.handled)toast(e.message,1)}
  finally{delete S.pending[name];S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView()}
}
/* Delete tunnel */
function del(x){confirmModal(t('confirm_del').replace('%s',x.name),t('delete_btn'),async()=>{
  try{await api('DELETE','/api/tunnels/'+x.name);toast(t('deleted'));S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView()}catch(e){if(!e.handled)toast(e.message,1)}
},true)}

/* ---------- tunnels ---------- */
const tfa=(k,a)=>t(k).replace(/\{(\w+)\}/g,(m,n)=>a&&a[n]!=null?a[n]:m);
/* Health-check text formatting (shared with runUpTest's result) */
function chkText(x){
  if(!x.code)return {title:x.title,hint:x.hint};
  const a=x.args||{};
  return {title:TR.en['hc_'+x.code]?tfa('hc_'+x.code,a):x.title,hint:TR.en['hh_'+x.code]?tfa('hh_'+x.code,a):x.hint};
}
/* Link test runner (handshake/data test) */
async function runUpTest(name){
  S.uptest=S.uptest||{};S.uptest[name]={busy:true};showView();
  try{S.uptest[name]={res:await api('POST','/api/tunnels/'+name+'/uplink-test',{})}}
  catch(e){S.uptest[name]={res:{ok:false,failed:'io',detail:e.message,steps:[]}}}
  showView();
}
/* Link test result UI */
function upTestResult(r){
  const rows=(r.steps||[]).map(s=>h('div',{class:'upstep '+(s.ok?'ok':'bad')},h('span',{class:'i',text:s.ok?'✓':'✗'}),h('span',{text:s.ok?t('ust_'+s.step):t('ue_'+s.step)}),h('span',{class:'ms',text:s.ms+' ms'})));
  return h('div',{class:'uptest'},...rows,
    r.ok?h('div',{class:'hint',text:t('upl_ok')+' · '+r.rtt_ms+' ms'}):r.detail?h('div',{class:'hint',text:r.detail}):null);
}
/* Uplink proxy-usage card (split uplink_mode) */
function uplinkCard(x){
  const c=x.config||{},u=x.uplink||{};
  const kv=(k,v)=>h('div',{class:'kvr'},h('span',{class:'lbl',text:k}),h('b',{dir:/^[\x00-\x7f×≈—]*$/.test(v)?'ltr':undefined,text:v}));
  if(x.role==='client'&&c.uplink_mode==='split'){
    const up=u.uplink_connected||0,want=c.uplink_conns||2,sh=u.proxy_share_pct,tr=(S.uptest||{})[x.name]||{};
    const btn=h('button',{class:'btn sm',disabled:!!tr.busy,onclick:()=>runUpTest(x.name),text:tr.busy?t('upl_testing'):t('upl_test')});
    return pcard('net',t('upl_title'),btn,
      kv(t('upl_state'),up>=want?t('upl_up'):(up?up+'/'+want:t('upl_down'))),
      kv(t('upl_rtt'),u.uplink_rtt_ms?u.uplink_rtt_ms+' ms':'—'),
      kv(t('upl_reconn'),String(u.uplink_reconnects??0)),
      kv(t('upl_share'),sh!=null&&u.downlink_bytes_spoof>0?sh.toFixed(2)+' %':'—'),
      kv(t('upl_mult'),sh>0&&u.downlink_bytes_spoof>0?'≈ '+Math.round(100/sh)+'×':'—'),
      kv(t('upl_used_total'),fmtB(u.usage_total||0)),
      kv(t('upl_used_today'),fmtB(u.usage_today||0)),
      kv(t('upl_used_month'),fmtB(u.usage_month||0)),
      h('div',{class:'hint',text:t('upl_used_hint')}),
      tr.res?upTestResult(tr.res):null);
  }
  if(x.role==='server'&&String(c.uplink_listen)==='true'){
    return pcard('net',t('upl_srv'),null,
      kv(t('upl_port'),'TCP '+(c.uplink_port||8443)),
      kv(t('upl_clients'),String(u.uplink_active??0)),
      kv(t('upl_fails'),String(u.uplink_auth_failed??0)),
      h('div',{class:'hint',text:t('upl_fw')}));
  }
  return null;
}
/* Uplink proxy-usage summary (Overview) */
async function runRevTest(name,target){
  S.revtest=S.revtest||{};S.revtest[name]={busy:true,target};showView();
  try{S.revtest[name]={res:await api('POST','/api/tunnels/'+name+'/reverse-test',{target}),target}}
  catch(e){S.revtest[name]={res:{ok:false,failed:'general',detail:e.message,steps:[]},target}}
  showView();
}
function reverseCard(x){
  const c=x.config||{};
  if(x.role!=='server'||!c.reverse_socks_listen)return null;
  const st=(S.revtest||{})[x.name]||{};
  const tin=h('input',{class:'mono',value:st.target||'127.0.0.1:8000',spellcheck:'false',autocomplete:'off'});
  const go=h('button',{class:'btn sm',disabled:!!st.busy,text:st.busy?t('rv_testing'):t('rv_test'),onclick:()=>runRevTest(x.name,tin.value.trim())});
  const r=st.res,rows=r?(r.steps||[]).map(q=>h('div',{class:'upstep '+(q.ok?'ok':'bad')},h('span',{class:'i',text:q.ok?'✓':'✗'}),h('span',{text:q.ok?t('rvs_'+q.step):t('rve_'+q.step)}),h('span',{class:'ms',text:q.ms+' ms'}))):[];
  return pcard('net',t('rv_title'),go,
    h('div',{class:'kvr'},h('span',{class:'lbl',text:t('rv_listen')}),h('b',{dir:'ltr',text:c.reverse_socks_listen})),
    h('label',{class:'f'},h('span',{text:t('rv_target')}),tin),
    r?h('div',{class:'uptest'},...rows,
      r.ok?h('div',{class:'hint',text:t('rv_ok')+' · '+r.bytes+' B · '+(r.first_line||'')}):h('div',{class:'hint fix',text:(r.detail||'')})):null,
    h('div',{class:'hint',text:t('rv_hint')}));
}
function brDotCls(st){
  return st==='healthy'?'ok':(st==='connecting'||st==='starting'||st==='degraded'||st==='recovering')?'warn':(st==='stopped'?'off':'bad');
}
function brPillCls(st){
  return st==='healthy'?'ok':(st==='connecting'||st==='starting'||st==='degraded'||st==='recovering')?'warn':(st==='stopped'?'dim':'bad');
}
function detectBridgeText(txt){
  const s=(txt||'').trim();
  if(!s) return '';
  if(/^\s*\[\s*Interface\s*\]/im.test(s)) return 'wireguard';
  if(/^\s*(?:--)?(remote|client|dev|proto)\b/im.test(s)||s.includes('<ca>')||s.includes('<connection>')) return 'openvpn';
  return '';
}
async function bridgeAct(name,action){
  S.brBusy=S.brBusy||{};
  S.brBusy[name]=action;showView();
  try{
    const r=await api('POST','/api/bridges/'+encodeURIComponent(name)+'/'+action,{});
    if(action==='test'){
      const ok=r.ok;
      toast(ok?(t('br_st_healthy')+(r.result&&r.result.ms?' · '+r.result.ms+' ms':'')):(fmtBrErr(r.result&&r.result.error)||t('br_st_down')),!ok);
    }else toast(t('saved'));
  }catch(e){if(!e.handled)toast(e.message,1)}
  finally{delete S.brBusy[name];S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView()}
}
function bridgeDeleteModal(b){
  confirmModal(t('br_del_ask').replace('%s',b.name),t('br_delete'),async()=>{
    try{await api('DELETE','/api/bridges/'+encodeURIComponent(b.name)+'?force=1');toast(t('deleted'));S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView()}
    catch(e){if(!e.handled)toast(e.message,1)}
  },true);
}
function bridgeDisconnectModal(x){
  const stopChk=h('input',{type:'checkbox',checked:true});
  const btn=h('button',{class:'btn dng',text:t('br_disconnect'),onclick:async()=>{
    btn.disabled=true;
    try{
      await api('DELETE','/api/tunnels/'+encodeURIComponent(x.name)+'/bridge',{stop_bridge:stopChk.checked});
      closeModal();toast(t('br_unlinked'));
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView();
    }catch(e){if(!e.handled)toast(e.message,1)}finally{btn.disabled=false}
  }});
  openModal([
    h('h3',{text:t('br_disconnect')+' · '+x.name}),
    h('label',{class:'row'},stopChk,h('span',{text:t('br_disc_stop')})),
    h('div',{class:'row'},btn,h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))
  ]);
}
/* ════ UNIFIED UPLINK PATH / BRIDGE MODAL (Direct | Manual SOCKS5 | Another Tunnel | Existing Bridge / LB | Import WG/OVPN) ════ */
function bridgeModal(x){
  const bridges=(S.ov&&S.ov.bridges)||[];
  const otherTuns=((S.ov&&S.ov.tunnels)||[]).filter(o=>o.role==='client'&&(o.config||{}).socks5_port&&(!x||o.name!==x.name));
  const c=(x&&x.config)||{};
  let mode='new';
  if(x){
    if(x.bridge&&x.bridge.kind==='tunnel') mode='tunnel';
    else if(x.bridge) mode='exist';
    else if(c.uplink_mode==='split') mode='manual';
    else mode='direct';
  }else if(bridges.length){
    mode='exist';
  }
  const body=h('div',{class:'stack'});
  const err=h('div',{class:'err'});
  const note=h('div',{});
  const noFill=el=>{if(!el)return;el.setAttribute('data-lpignore','true');el.setAttribute('autocomplete','new-password');el.readOnly=true;const u=()=>{el.readOnly=false};el.addEventListener('focus',u,{once:true});el.addEventListener('pointerdown',u,{once:true})};

  // Direct spoof pane (only when editing a tunnel's path)
  const directPane=x?h('div',{class:'stack'},
    h('div',{class:'br-note'},t('br_direct_hint'))):null;

  // Manual SOCKS5 pane (only when editing a tunnel's path)
  let manProxy=null, manPort=null, manUser=null, manPass=null, manConns=null, manClrPw=null;
  let manualPane=null;
  if(x){
    manProxy=h('input',{class:'mono',value:(x.bridge?'':(c.uplink_proxy||'')),placeholder:'127.0.0.1:10808',autocomplete:'off',spellcheck:'false'});
    manPort=h('input',{class:'mono',type:'number',min:'1',max:'65535',value:String(c.uplink_port||8443)});
    manUser=h('input',{class:'mono',value:c.uplink_proxy_user||'',placeholder:'optional',spellcheck:'false'});
    manPass=h('input',{class:'mono',type:'password',value:'',placeholder:c.has_proxy_pass?'••••••••':'optional',spellcheck:'false'});
    manConns=h('input',{class:'mono',type:'number',min:'1',max:'4',value:String(c.uplink_conns||2)});
    noFill(manUser);noFill(manPass);
    let clrRow=null;
    if(c.has_proxy_pass){
      manClrPw=h('input',{type:'checkbox'});
      clrRow=h('div',{class:'clr-row'},manClrPw,h('span',{text:t('clear_proxy_pass'),onclick:()=>{manClrPw.checked=!manClrPw.checked}}));
    }
    const quickRow=otherTuns.length?h('div',{class:'quick-row'},h('span',{class:'lbl',text:t('tun_quick_proxy')}),
      otherTuns.map(o=>h('button',{class:'btn xs mono ltr',type:'button',text:`${o.name} (127.0.0.1:${o.config.socks5_port})`,onclick:()=>{
        manProxy.value='127.0.0.1:'+o.config.socks5_port;manUser.value='';manPass.value='';if(manClrPw)manClrPw.checked=true;
      }}))):null;
    manualPane=h('div',{class:'stack'},
      h('div',{class:'hint',text:t('br_manual_hint')}),
      h('div',{class:'two'},
        h('label',{class:'f'},h('span',{text:t('f_upproxy')}),manProxy,h('div',{class:'hint',text:t('h_upproxy')}),quickRow),
        h('label',{class:'f'},h('span',{text:t('f_upsport')}),manPort,h('div',{class:'hint',text:t('h_upsport')}))),
      h('div',{class:'two'},
        h('label',{class:'f'},h('span',{text:t('f_upuser')}),manUser),
        h('label',{class:'f'},h('span',{text:t('f_uppass')}),manPass,h('div',{class:'hint',text:t('h_uppass_opt')}),clrRow)),
      h('label',{class:'f'},h('span',{text:t('f_upconns')}),manConns));
  }

  // Import WG / OpenVPN pane
  const nameIn=h('input',{class:'mono',placeholder:t('br_name_ph'),value:(x&&x.bridge&&x.bridge.kind!=='tunnel'&&x.bridge.name!=='__lb__'&&x.bridge.name)||''});
  const cfgIn=h('textarea',{class:'br-cfg',placeholder:t('br_cfg_ph'),spellcheck:'false'});
  const detTag=h('span',{class:'br-kind',text:''});detTag.hidden=true;
  const userIn=h('input',{class:'mono',autocomplete:'off',placeholder:'username'});
  const passIn=h('input',{type:'password',autocomplete:'new-password',placeholder:'password'});
  const authRow=h('div',{class:'two'},
    h('label',{class:'f'},h('span',{text:t('br_user')}),userIn),
    h('label',{class:'f'},h('span',{text:t('br_pass')}),passIn));
  authRow.hidden=true;
  const syncDet=()=>{
    const k=detectBridgeText(cfgIn.value);
    if(k){detTag.textContent=t('br_detected')+': '+(k==='wireguard'?'WireGuard':'OpenVPN');detTag.hidden=false}
    else detTag.hidden=true;
    authRow.hidden=k!=='openvpn';
  };
  cfgIn.addEventListener('input',syncDet);
  const fileIn=h('input',{type:'file',accept:'.conf,.ovpn,.txt'});fileIn.hidden=true;
  fileIn.addEventListener('change',async()=>{
    const f=fileIn.files&&fileIn.files[0];if(!f)return;
    cfgIn.value=await f.text();
    if(!nameIn.value.trim()){
      const clean=f.name.replace(/\.(conf|ovpn|txt)$/i,'').toLowerCase().replace(/[^a-z0-9_-]+/g,'-').replace(/^-+|-+$/g,'').slice(0,24);
      if(clean) nameIn.value=clean;
    }
    syncDet();
  });
  const lb=(S.ov&&S.ov.bridge_lb)||null;
  const pickOpts=bridges.map(b=>h('option',{value:b.name,text:`${b.name} (${b.kind==='wireguard'?'WG':'OVPN'} · ${b.proxy} · ${t('br_st_'+(b.state||'down'))})`}));
  if(x&&lb&&(lb.enabled||bridges.length>1)) pickOpts.unshift(h('option',{value:'__lb__',text:`⚡ ${t('br_lb_pool_opt')} (${lb.proxy} · ${lb.mode})`}));
  const pickSel=h('select',{},pickOpts);
  if(x&&x.bridge&&(x.bridge.name==='__lb__'||bridges.some(b=>b.name===x.bridge.name))) pickSel.value=x.bridge.name;

  const tunSel=h('select',{},otherTuns.map(o=>{
    const st=tunState(o);
    return h('option',{value:'__tunnel:'+o.name,text:`${o.name} (127.0.0.1:${o.config.socks5_port} · ${t(st)})`});
  }));
  if(x&&x.bridge&&x.bridge.kind==='tunnel'&&otherTuns.some(o=>o.name===x.bridge.tunnel)) tunSel.value='__tunnel:'+x.bridge.tunnel;

  const newPane=h('div',{class:'stack'},
    h('div',{class:'br-file'},
      h('button',{class:'btn sm',type:'button',onclick:()=>fileIn.click(),text:t('br_load_file')}),
      fileIn,detTag),
    h('label',{class:'f'},h('span',{text:t('br_cfg_lbl')}),cfgIn),
    h('label',{class:'f'},h('span',{text:t('br_name')}),nameIn),
    authRow);
  const existPane=h('div',{class:'stack'},
    bridges.length?h('label',{class:'f'},h('span',{text:t('br_pick')}),pickSel):h('div',{class:'hint',text:t('br_no_exist')}));
  const tunPane=h('div',{class:'stack'},
    otherTuns.length?h('label',{class:'f'},h('span',{text:t('br_tun_pick')}),tunSel):h('div',{class:'hint',text:t('br_tun_none')}));

  const tabDir=x?h('button',{class:'btn sm',type:'button',text:t('br_tab_direct'),onclick:()=>{mode='direct';drawMode()}}):null;
  const tabMan=x?h('button',{class:'btn sm',type:'button',text:t('br_tab_manual'),onclick:()=>{mode='manual';drawMode()}}):null;
  const tabTun=x?h('button',{class:'btn sm',type:'button',text:t('br_tab_tun')+(otherTuns.length?' ('+otherTuns.length+')':''),onclick:()=>{mode='tunnel';drawMode()}}):null;
  const tabEx=h('button',{class:'btn sm',type:'button',text:t('br_tab_exist')+(bridges.length?' ('+bridges.length+')':''),onclick:()=>{mode='exist';drawMode()}});
  const tabNew=h('button',{class:'btn sm',type:'button',text:t('br_tab_new'),onclick:()=>{mode='new';drawMode()}});
  const tabs=h('div',{class:'seg'},tabDir,tabMan,tabTun,tabEx,tabNew);
  const goBtn=h('button',{class:'btn pri',type:'button',text:t('br_go')});

  function drawMode(){
    if(tabDir) tabDir.className=mode==='direct'?'on':'';
    if(tabMan) tabMan.className=mode==='manual'?'on':'';
    if(tabTun) tabTun.className=mode==='tunnel'?'on':'';
    tabEx.className=mode==='exist'?'on':'';
    tabNew.className=mode==='new'?'on':'';
    err.textContent='';note.replaceChildren();
    body.replaceChildren(mode==='direct'?directPane:mode==='manual'?manualPane:mode==='tunnel'?tunPane:mode==='exist'?existPane:newPane);
    goBtn.textContent=mode==='direct'?t('br_direct_go'):mode==='manual'?t('br_manual_go'):t('br_go');
    goBtn.disabled=(mode==='exist'&&!bridges.length)||(mode==='tunnel'&&!otherTuns.length);
  }
  goBtn.addEventListener('click',async()=>{
    err.textContent='';note.replaceChildren();
    if(mode==='direct'&&x){
      goBtn.disabled=true;
      try{
        await api('PUT','/api/tunnels/'+encodeURIComponent(x.name),{uplink_mode:'direct',unbind_bridge:true});
        S.ov=await api('GET','/api/overview').catch(()=>S.ov);
        closeModal();toast(t('br_switched_direct'));showView();
      }catch(e){if(!e.handled)err.textContent=e.message}finally{goBtn.disabled=false}
      return;
    }
    if(mode==='manual'&&x){
      const payload={
        uplink_mode:'split',
        unbind_bridge:true,
        uplink_proxy:manProxy.value.trim(),
        uplink_port:+manPort.value||8443,
        uplink_proxy_user:manUser.value.trim(),
        uplink_proxy_pass:manPass.value,
        uplink_conns:+manConns.value||2
      };
      if(manClrPw&&manClrPw.checked){payload.clear_proxy_pass=true;payload.uplink_proxy_pass=''}
      goBtn.disabled=true;
      try{
        await api('PUT','/api/tunnels/'+encodeURIComponent(x.name),payload);
        S.ov=await api('GET','/api/overview').catch(()=>S.ov);
        closeModal();toast(t('br_switched_manual'));showView();
      }catch(e){
        if(!e.handled){
          const er=(e.data&&e.data.errors)||{};
          const detail=Object.entries(er).map(([k,v])=>k+': '+v).join(' · ');
          err.textContent=detail?(e.message+' — '+detail):e.message;
        }
      }finally{goBtn.disabled=false}
      return;
    }
    const payload={verify:true};
    if(mode==='new'){
      if(!cfgIn.value.trim()){err.textContent=t('br_cfg_ph');return}
      payload.config=cfgIn.value;
      if(nameIn.value.trim()) payload.bridge_name=nameIn.value.trim();
      if(userIn.value.trim()){payload.vpn_user=userIn.value.trim();payload.vpn_pass=passIn.value}
    }else if(mode==='tunnel'){
      payload.bridge_name=tunSel.value;
    }else{
      payload.bridge_name=pickSel.value;
    }
    goBtn.disabled=true;
    note.replaceChildren(h('div',{class:'br-note'},h('span',{class:'spin'}),' ',t('br_connecting')));
    try{
      const url=x?('/api/tunnels/'+encodeURIComponent(x.name)+'/bridge'):'/api/bridges';
      if(!x&&payload.bridge_name){payload.name=payload.bridge_name;delete payload.bridge_name}
      const r=await api('POST',url,payload);
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);
      closeModal();
      const ok=r.bridge&&r.bridge.verified;
      toast(ok?t('br_connected'):t('br_connected_warn'),false);
      showView();
    }catch(e){
      note.replaceChildren();
      if(!e.handled) err.textContent=e.message;
    }finally{goBtn.disabled=false}
  });
  drawMode();
  openModal([
    h('h3',{text:(x?t('up_path_title'):t('br_connect'))+(x?' · '+x.name:'')}),
    !x&&h('div',{class:'hint',text:t('br_cta_hint')}),
    tabs,body,note,err,
    h('div',{class:'row'},goBtn,h('button',{class:'btn',type:'button',onclick:closeModal,text:t('cancel')}))
  ]);
}
function fmtBrErr(err){
  if(!err) return '';
  const s=String(err);
  if(/connection refused|errno 61|errno 111/i.test(s)) return t('br_err_refused');
  return s;
}
function extractEndpointPreview(txt){
  const m1=txt.match(/^\s*Endpoint\s*=\s*([^\s#;]+)/mi);
  if(m1) return m1[1];
  const m2=txt.match(/^\s*remote\s+(\S+)(?:\s+(\d+))?/mi);
  if(m2) return m2[1]+(m2[2]?':'+m2[2]:'');
  return '';
}
function cleanBridgeSlug(raw,fallback){
  const s=String(raw||'').replace(/\.(conf|ovpn|txt)$/i,'').toLowerCase().replace(/[^a-z0-9_-]+/g,'-').replace(/^[^a-z0-9]+|[-_]+$/g,'').slice(0,24);
  return s||fallback||'br-1';
}
/* ════ MULTI-CONFIG BATCH IMPORT MODAL (multiple WG .conf + OpenVPN .ovpn -> LB) ════ */
function importBridgesModal(preBindTunnel){
  const items=[];
  const listEl=h('div',{class:'br-qlist'});
  const err=h('div',{class:'err'});
  const note=h('div',{});
  const pasteIn=h('textarea',{class:'br-cfg br-cfg-sm',placeholder:t('br_cfg_ph'),spellcheck:'false'});
  const userIn=h('input',{class:'mono',autocomplete:'off',placeholder:'username'});
  const passIn=h('input',{type:'password',autocomplete:'new-password',placeholder:'password'});
  const authRow=h('div',{class:'two'},
    h('label',{class:'f'},h('span',{text:t('br_user')}),userIn),
    h('label',{class:'f'},h('span',{text:t('br_pass')}),passIn));
  authRow.hidden=true;

  const inLbChk=h('input',{type:'checkbox',checked:true});
  const enLbChk=h('input',{type:'checkbox',checked:true});
  const tuns=((S.ov&&S.ov.tunnels)||[]).filter(x=>x.role==='client'&&(x.config||{}).transport!=='tcp');
  const bindSel=h('select',{},[h('option',{value:'',text:t('br_auto_bind_none')}),...tuns.map(x=>h('option',{value:x.name,text:x.name}))]);
  if(preBindTunnel) bindSel.value=preBindTunnel;
  const goBtn=h('button',{class:'btn pri',type:'button',text:t('br_import_go').replace('%s','0')});

  const addRaw=(text,fname)=>{
    const parts=text.split(/^\s*---\s*$/m).map(s=>s.trim()).filter(Boolean);
    for(const part of parts){
      const kind=detectBridgeText(part);
      if(!kind){err.textContent='Could not detect WireGuard or OpenVPN in '+(fname||'pasted text');continue}
      const base=cleanBridgeSlug(fname,(kind==='wireguard'?'wg':'ovpn')+'-'+(items.length+1));
      let name=base, n=2;
      while(items.some(i=>i.name===name)) name=(base.slice(0,20)+'-'+(n++));
      items.push({name,kind,config:part,endpoint:extractEndpointPreview(part),prio:10*(items.length+1),weight:1});
    }
    drawQueue();
  };

  const fileIn=h('input',{type:'file',accept:'.conf,.ovpn,.txt',multiple:true});fileIn.hidden=true;
  fileIn.addEventListener('change',async()=>{
    err.textContent='';
    const fs=Array.from(fileIn.files||[]);
    for(const f of fs){ addRaw(await f.text(), f.name); }
    fileIn.value='';
  });

  function drawQueue(){
    const hasOvpn=items.some(i=>i.kind==='openvpn');
    authRow.hidden=!hasOvpn;
    goBtn.textContent=t('br_import_go').replace('%s',String(items.length));
    goBtn.disabled=items.length===0;
    if(!items.length){
      listEl.replaceChildren(h('div',{class:'hint',text:t('br_queue_empty')}));
      return;
    }
    listEl.replaceChildren(...items.map((it,idx)=>{
      const nIn=h('input',{class:'mono br-qin',value:it.name,oninput:()=>{it.name=nIn.value.trim().toLowerCase()}});
      const pIn=h('input',{type:'number',class:'br-qnum',min:'1',max:'100',value:String(it.prio),title:t('br_opt_prio'),oninput:()=>{it.prio=+pIn.value||10}});
      const wIn=h('input',{type:'number',class:'br-qnum',min:'1',max:'100',value:String(it.weight),title:t('br_opt_weight'),oninput:()=>{it.weight=+wIn.value||1}});
      return h('div',{class:'br-qrow'},
        h('span',{class:'br-kind',text:it.kind==='wireguard'?'WG':'OVPN'}),
        nIn,
        h('span',{class:'lbl mono ltr br-qep',text:it.endpoint||'—'}),
        h('label',{class:'br-qlbl',title:t('br_opt_prio')},'P',pIn),
        h('label',{class:'br-qlbl',title:t('br_opt_weight')},'W',wIn),
        h('button',{class:'btn xs dng',type:'button',title:t('del'),onclick:()=>{items.splice(idx,1);drawQueue()},text:'×'}));
    }));
  }

  goBtn.addEventListener('click',async()=>{
    if(pasteIn.value.trim()&&!items.length){ addRaw(pasteIn.value,''); pasteIn.value=''; if(!items.length)return; }
    err.textContent='';note.replaceChildren();goBtn.disabled=true;
    note.replaceChildren(h('div',{class:'br-note'},h('span',{class:'spin'}),' ',t('br_connecting')));
    try{
      const r=await api('POST','/api/bridges/batch',{
        items:items.map(i=>({name:i.name,config:i.config,prio:i.prio,weight:i.weight,in_lb:inLbChk.checked})),
        in_lb:inLbChk.checked,
        enable_lb:enLbChk.checked,
        bind_tunnel:bindSel.value||'',
        vpn_user:userIn.value.trim(),
        vpn_pass:passIn.value,
        verify:true
      });
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);
      closeModal();
      toast(t('br_imported_ok').replace('%s',String(r.imported||items.length)));
      showView();
    }catch(e){note.replaceChildren();if(!e.handled)err.textContent=e.message}
    finally{goBtn.disabled=items.length===0}
  });

  drawQueue();
  openModal([
    h('h3',{text:t('br_import_multi')}),
    h('div',{class:'hint',text:t('br_import_sub')}),
    h('div',{class:'br-file'},
      h('button',{class:'btn sm pri',type:'button',onclick:()=>fileIn.click(),text:t('br_pick_files')}),
      fileIn,
      h('button',{class:'btn sm',type:'button',onclick:()=>{if(!pasteIn.value.trim())return;err.textContent='';addRaw(pasteIn.value,'');pasteIn.value=''},text:t('br_paste_add')})),
    pasteIn,
    h('div',{class:'lbl',text:t('br_queue')}),
    listEl,
    authRow,
    h('div',{class:'stack br-imp-opts'},
      h('label',{class:'row'},inLbChk,h('span',{text:t('br_add_all_lb')})),
      h('label',{class:'row'},enLbChk,h('span',{text:t('br_auto_en_lb')})),
      tuns.length?h('label',{class:'f'},h('span',{text:t('br_auto_bind')}),bindSel):null),
    note,err,
    h('div',{class:'row'},goBtn,h('button',{class:'btn',type:'button',onclick:closeModal,text:t('cancel')}))
  ]);
}
function bridgeChecksEl(b){
  const item=(lbl,v)=>h('span',{class:'br-chk '+(v===true?'ok':v===false?'bad':'dim'),text:(v===true?'✓ ':v===false?'✕ ':'· ')+lbl});
  return h('div',{class:'br-checks'},
    item('SOCKS5',b.socks_ok),
    item('TCP',b.tcp_ok),
    item('TLS',b.tls_ok),
    b.dns_ok!=null?item('DNS',b.dns_ok):null);
}
/* Sleek single-row Uplink Path bar inside Tunnel page (replaces scattered bridge buttons) */
function bridgeCard(x){
  if(x.role!=='client'||(x.config||{}).transport==='tcp') return null;
  const c=x.config||{}, b=x.bridge;
  let modeLbl=t('br_uplink_direct'), detail='', pillEl=null;
  if(b){
    const st=b.state||'connecting';
    const isLb=b.name==='__lb__';
    const isTun=b.kind==='tunnel';
    modeLbl=isLb?t('br_lb_title'):(isTun?(t('br_tun_lbl')+': '+(b.tunnel||b.name.replace(/^__tunnel:/,''))):(t('br_manage')+': '+b.name));
    detail=(isLb?b.endpoint:(isTun?('SOCKS5 · '+b.proxy):((b.kind==='wireguard'?'WireGuard':'OpenVPN')+' · '+b.proxy)));
    pillEl=h('span',{class:'pill sm '+brPillCls(st)},h('i',{class:'dot '+brDotCls(st)}),' ',t('br_st_'+st)+(b.ms?' · '+b.ms+' ms':''));
  }else if(c.uplink_mode==='split'){
    modeLbl=t('br_uplink_manual');
    detail=c.uplink_proxy||'plain TCP';
    pillEl=h('span',{class:'pill sm ok',text:'SOCKS5'});
  }
  return h('div',{class:'pc br-strip'},
    h('div',{class:'br-strip-l'},
      ico('bridges'),
      h('div',{class:'stack-xs'},
        h('div',{class:'row'},h('span',{class:'lbl',text:t('br_uplink_strip')+':'}),h('b',{text:modeLbl}),pillEl),
        detail?h('div',{class:'hint mono ltr',text:detail}):null)),
    h('div',{class:'row'},
      h('button',{class:'btn sm pri',type:'button',onclick:()=>bridgeModal(x),text:t('br_uplink_change')}),
      b?h('button',{class:'btn sm dng',type:'button',onclick:()=>bridgeDisconnectModal(x),text:t('br_disconnect')}):null,
      h('button',{class:'btn sm',type:'button',onclick:()=>{S.view='bridges';renderShell()},text:t('br_manage_all')})));
}
function bridgeOverview(o){
  const bs=o.bridges||[], lb=o.bridge_lb;
  if(!bs.length) return null;
  const rows=bs.slice(0,4).map(b=>{
    const st=b.state||'connecting';
    return h('div',{class:'br-row'},
      h('i',{class:'dot '+brDotCls(st)}),
      h('b',{text:b.name}),
      h('span',{class:'br-kind',text:b.kind==='wireguard'?'WG':'OVPN'}),
      h('span',{class:'lbl mono ltr',text:b.proxy}),
      h('span',{class:'pill sm '+brPillCls(st),text:t('br_st_'+st)+(b.ms?' · '+b.ms+' ms':'')}),
      b.in_lb!==false?h('span',{class:'tag',text:'LB'}):null,
      h('span',{class:'grow'}),
      h('span',{class:'lbl mono ltr',text:fmtB((b.rx_bytes||0)+(b.tx_bytes||0))}));
  });
  const act=h('button',{class:'btn xs',type:'button',onclick:()=>{S.view='bridges';renderShell()},text:t('br_manage_all')});
  const sub=lb&&lb.enabled?h('div',{class:'hint mono ltr'},'LB: ',t('br_lb_m_'+(lb.mode||'failover')),' · socks5://',lb.proxy):null;
  return pcard('bridges',t('bridges'),act,h('div',{},sub,rows));
}
/* ════════════════════════ BRIDGES & LOAD BALANCER PAGE (COMPACT TABBED UX) ════════════════════════ */
async function toggleBridgeInLb(b,checked){
  try{
    await api('PUT','/api/bridges/'+encodeURIComponent(b.name),{in_lb:checked});
    S.ov=await api('GET','/api/overview').catch(()=>S.ov);
    toast(t('saved'));showView();
  }catch(e){if(!e.handled)toast(e.message,1)}
}
async function toggleTunnelOnLb(tun,checked){
  try{
    if(checked){
      await api('POST','/api/tunnels/'+encodeURIComponent(tun.name)+'/bridge',{bridge_name:'__lb__',verify:false});
      toast(t('br_connected'));
    }else{
      await api('DELETE','/api/tunnels/'+encodeURIComponent(tun.name)+'/bridge',{stop_bridge:false});
      toast(t('br_unlinked'));
    }
    S.ov=await api('GET','/api/overview').catch(()=>S.ov);
    showView();
  }catch(e){if(!e.handled)toast(e.message,1)}
}
function bridgeOptionsModal(b){
  const wIn=h('input',{type:'number',min:'1',max:'100',value:String(b.weight??1)});
  const pIn=h('input',{type:'number',min:'1',max:'100',value:String(b.prio??10)});
  const lbChk=h('input',{type:'checkbox',checked:b.in_lb!==false});
  const mtuIn=h('input',{type:'number',min:'0',max:'1500',value:String(b.mtu??0)});
  const portIn=h('input',{type:'number',min:'1024',max:'65535',value:String(b.port||'')});
  const probesIn=h('textarea',{class:'br-cfg br-probes',spellcheck:'false',value:(b.probe_targets||[]).join('\n')});
  const err=h('div',{class:'err'});
  const saveBtn=h('button',{class:'btn pri',type:'button',text:t('save'),onclick:async()=>{
    err.textContent='';saveBtn.disabled=true;
    try{
      await api('PUT','/api/bridges/'+encodeURIComponent(b.name),{
        weight:+wIn.value||1, prio:+pIn.value||10, in_lb:lbChk.checked,
        mtu:+mtuIn.value||0, port:+portIn.value||undefined, probe_targets:probesIn.value
      });
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);
      closeModal();toast(t('saved'));showView();
    }catch(e){if(!e.handled)err.textContent=e.message}finally{saveBtn.disabled=false}
  }});
  openModal([
    h('h3',{text:t('br_opt_title')+' · '+b.name}),
    h('div',{class:'two'},
      h('label',{class:'f'},h('span',{text:t('br_opt_prio')}),pIn),
      h('label',{class:'f'},h('span',{text:t('br_opt_weight')}),wIn)),
    h('div',{class:'two'},
      h('label',{class:'f'},h('span',{text:t('br_opt_port')}),portIn),
      h('label',{class:'f'},h('span',{text:t('br_opt_mtu')}),mtuIn)),
    h('label',{class:'row'},lbChk,h('span',{text:t('br_opt_inlb')})),
    h('label',{class:'f'},h('span',{text:t('br_opt_probes')}),probesIn),
    err,
    h('div',{class:'row'},saveBtn,h('button',{class:'btn',type:'button',onclick:closeModal,text:t('cancel')}))
  ]);
}
function bridgeBindModal(targetBridge){
  const srcTun=targetBridge.startsWith('__tunnel:')?targetBridge.slice(9):'';
  const tuns=((S.ov&&S.ov.tunnels)||[]).filter(x=>x.role==='client'&&(x.config||{}).transport!=='tcp'&&(!srcTun||x.name!==srcTun));
  if(!tuns.length){toast(t('br_bind_none'),1);return}
  const sel=h('select',{},tuns.map(x=>h('option',{value:x.name,text:x.name+(x.bridge?' ('+(x.bridge.kind==='tunnel'?t('br_tun_lbl')+': '+x.bridge.tunnel:t('br_manage')+': '+x.bridge.name)+')':'')})));
  const err=h('div',{class:'err'});
  const goBtn=h('button',{class:'btn pri',type:'button',text:t('br_bind_go'),onclick:async()=>{
    err.textContent='';goBtn.disabled=true;
    try{
      await api('POST','/api/tunnels/'+encodeURIComponent(sel.value)+'/bridge',{bridge_name:targetBridge,verify:true});
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);
      closeModal();toast(t('br_connected'));showView();
    }catch(e){if(!e.handled)err.textContent=e.message}finally{goBtn.disabled=false}
  }});
  const label=targetBridge==='__lb__'?t('br_lb_title'):(srcTun?(t('br_tun_lbl')+': '+srcTun):targetBridge);
  openModal([
    h('h3',{text:t('br_bind_title')+' · '+label}),
    h('label',{class:'f'},h('span',{text:t('br_bind_pick')}),sel),
    err,
    h('div',{class:'row'},goBtn,h('button',{class:'btn',type:'button',onclick:closeModal,text:t('cancel')}))
  ]);
}
function viewBridges(m){
  const o=S.ov||{};
  const bs=o.bridges||[];
  const lb=o.bridge_lb||{enabled:false,mode:'failover',port:18100,proxy:'127.0.0.1:18100',sticky:false,kill_on_down:true,attempts:3,dial_ms:8000,total_ms:20000,state:'stopped',pool_healthy:0,pool_total:0,bound_tunnels:[]};
  const sum=o.bridge_summary||{total:bs.length,healthy:0,degraded:0,down:0,stopped:0,connecting:0,rx_bytes:0,tx_bytes:0,rate_rx:0,rate_tx:0,active_conns:0,total_conns:0};
  const totBytes=(sum.rx_bytes||0)+(sum.tx_bytes||0);
  if(!S.brTab) S.brTab='configs';

  // Compact header bar with live summary pills
  const testAllBtn=h('button',{class:'btn sm',type:'button',disabled:!bs.length,title:t('br_test_all'),text:t('br_test_all'),onclick:async()=>{
    testAllBtn.disabled=true;testAllBtn.textContent=t('br_verifying');
    try{
      await api('POST','/api/bridges/test-all',{});
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);
      toast(t('saved'));showView();
    }catch(e){if(!e.handled)toast(e.message,1)}finally{testAllBtn.disabled=false;testAllBtn.textContent=t('br_test_all')}
  }});
  const headBar=h('div',{class:'br-bar'},
    h('div',{class:'row'},
      h('h2',{class:'br-h2',text:t('bridges')}),
      h('span',{class:'pill sm '+(sum.healthy>0?'ok':'dim'),text:`${sum.healthy||0}/${sum.total||0} ${t('br_st_healthy')}`}),
      h('span',{class:'tag mono ltr',text:fmtB(totBytes)}),
      lb.enabled?h('button',{class:'btn xs mono ltr',type:'button',title:t('copy'),onclick:()=>copy('socks5://'+lb.proxy),text:'LB '+lb.proxy}):null),
    h('div',{class:'row'},
      testAllBtn,
      btn({icon:'plus',variant:'primary',sm:true,label:t('br_import_multi'),onclick:()=>importBridgesModal('')})));

  // Sub-tabs: VPN Configs | Load Balancer | Monitoring & Usage
  const tabs=[
    ['configs',t('br_tab_configs')+' ('+bs.length+')'],
    ['lb',t('br_tab_lb')+(lb.enabled?' · '+lb.pool_total:'')],
    ['monitor',t('br_tab_mon')]
  ];
  const tabBar=h('div',{class:'seg br-tabs'},tabs.map(([k,lbl])=>
    h('button',{class:S.brTab===k?'on':'',type:'button',onclick:()=>{S.brTab=k;showView()},text:lbl})));

  let body;
  if(S.brTab==='configs'){
    let vpnEl;
    if(!bs.length){
      vpnEl=h('div',{class:'pc br-card br-empty'},
        ico('bridges'),
        h('h3',{text:t('br_empty_title')}),
        h('div',{class:'hint',text:t('br_empty_hint')}),
        btn({icon:'plus',variant:'primary',label:t('br_import_multi'),onclick:()=>importBridgesModal('')}));
    }else{
      vpnEl=h('div',{class:'pc br-compact-list'},bs.map(b=>{
        const busy=(S.brBusy||{})[b.name];
        const st=b.state||'connecting';
        const isUp=b.desired==='up';
        const bTot=(b.rx_bytes||0)+(b.tx_bytes||0);
        const pct=totBytes>0?Math.round(bTot*100/totBytes):0;
        const lbSw=h('input',{type:'checkbox',checked:b.in_lb!==false,onchange:()=>toggleBridgeInLb(b,lbSw.checked)});
        const errTxt=fmtBrErr(b.error);
        return h('div',{class:'br-item'},
          h('div',{class:'br-item-main'},
            h('div',{class:'br-item-id'},
              h('i',{class:'dot '+brDotCls(st)}),
              h('b',{text:b.name}),
              h('span',{class:'br-kind',text:b.kind==='wireguard'?'WG':'OVPN'}),
              h('span',{class:'pill sm '+brPillCls(st),title:errTxt||'',text:t('br_st_'+st)+(b.ms?' · '+b.ms+' ms':'')}),
              h('span',{class:'lbl mono ltr',text:b.endpoint||'—'}),
              h('button',{class:'btn xs mono ltr',type:'button',title:t('copy'),onclick:()=>copy('socks5://'+b.proxy),text:':'+b.port})),
            h('div',{class:'br-item-sub'},
              bridgeChecksEl(b),
              h('span',{class:'lbl mono ltr',text:`↓${fmtB(b.rx_bytes||0)} ↑${fmtB(b.tx_bytes||0)} · ${b.active_conns||0}c`}),
              b.bound_tunnels&&b.bound_tunnels.length?h('span',{class:'tag',text:'→ '+b.bound_tunnels.join(', ')}):null,
              errTxt?h('span',{class:'br-err-inline',text:errTxt}):null)),
          h('div',{class:'br-item-right'},
            h('label',{class:'br-inlb-pill',title:t('br_opt_inlb')},lbSw,h('span',{text:t('br_in_lb_short')}),h('span',{class:'mono lbl',text:`P${b.prio??10}·W${b.weight??1}`})),
            h('div',{class:'row br-item-acts'},
              h('button',{class:'btn xs pri',type:'button',disabled:!!busy,title:t('br_verify'),onclick:()=>bridgeAct(b.name,'test'),text:busy==='test'?'…':t('br_test_short')}),
              h('button',{class:'btn xs',type:'button',disabled:!!busy,title:isUp?t('br_stop'):t('br_start'),onclick:()=>bridgeAct(b.name,isUp?'stop':'start'),text:isUp?t('br_stop'):t('br_start')}),
              h('button',{class:'btn xs',type:'button',title:t('br_options'),onclick:()=>bridgeOptionsModal(b),text:t('br_edit_short')}),
              h('button',{class:'btn xs dng',type:'button',title:t('del'),onclick:()=>bridgeDeleteModal(b),text:'×'}))));
      }));
    }
    const reusableTuns=(o.tunnels||[]).filter(x=>x.role==='client'&&(x.config||{}).socks5_port);
    const tunBridgeCard=reusableTuns.length?pcard('tunnels',t('br_tun_card'),null,
      h('div',{class:'br-compact-list'},reusableTuns.map(tn=>{
        const st=tunState(tn), sp=tn.config.socks5_port, px='127.0.0.1:'+sp;
        const users=(o.tunnels||[]).filter(u=>u.name!==tn.name&&u.bridge&&u.bridge.kind==='tunnel'&&u.bridge.tunnel===tn.name).map(u=>u.name);
        return h('div',{class:'br-item'},
          h('div',{class:'br-item-main'},
            h('div',{class:'br-item-id'},
              h('i',{class:'dot '+({active:'ok',pending:'warn'}[st]||'bad')}),
              h('b',{text:tn.name}),
              h('span',{class:'br-kind',text:'SOCKS5'}),
              h('span',{class:'pill sm '+({active:'ok',pending:'warn'}[st]||'bad'),text:t(st)}),
              h('button',{class:'btn xs mono ltr',type:'button',title:t('copy'),onclick:()=>copy(px),text:px}),
              users.length?h('span',{class:'tag',text:'→ '+users.join(', ')}):null)),
          h('div',{class:'br-item-right'},
            h('button',{class:'btn xs pri',type:'button',disabled:reusableTuns.length<2,onclick:()=>bridgeBindModal('__tunnel:'+tn.name),text:t('br_tun_use')})));
      }))):null;
    body=h('div',{class:'stack'},vpnEl,tunBridgeCard);
  }else if(S.brTab==='lb'){
    const clientTuns=(o.tunnels||[]).filter(x=>x.role==='client'&&(x.config||{}).transport!=='tcp');
    const poolMembers=bs.filter(b=>b.in_lb!==false);
    const lbSt=lb.enabled?(lb.state||'connecting'):'stopped';

    // Visual 3-stage routing pipeline diagram: Tunnels -> Load Balancer -> Pool
    const flow=h('div',{class:'pc br-flow'},
      h('div',{class:'br-fnode'},
        h('span',{class:'lbl',text:t('br_flow_in')}),
        h('div',{class:'br-fchips'},lb.bound_tunnels&&lb.bound_tunnels.length?lb.bound_tunnels.map(tn=>h('span',{class:'tag',text:tn})):h('span',{class:'hint',text:t('br_flow_no_tun')}))),
      h('span',{class:'br-farrow',text:'→'}),
      h('div',{class:'br-fnode br-fnode-mid'},
        h('div',{class:'row'},h('span',{class:'lbl',text:t('br_flow_lb')}),h('span',{class:'pill sm '+brPillCls(lbSt),text:t('br_st_'+lbSt)})),
        h('b',{class:'mono ltr',text:lb.enabled?('socks5://'+lb.proxy):t('c_off')}),
        h('span',{class:'hint',text:t('br_lb_m_'+(lb.mode||'failover'))})),
      h('span',{class:'br-farrow',text:'→'}),
      h('div',{class:'br-fnode'},
        h('span',{class:'lbl',text:t('br_flow_out')+' ('+poolMembers.length+')'}),
        h('div',{class:'br-fchips'},poolMembers.length?poolMembers.map(b=>h('span',{class:'tag'},h('i',{class:'dot '+brDotCls(b.state||'down')}),' ',b.name)):h('span',{class:'hint',text:t('br_flow_no_pool')}))));

    // Left column: Connected Tunnels (1-click toggles) + Pool Members
    const tunBox=h('div',{class:'pc stack-sm'},
      h('div',{class:'pch'},ico('tunnels'),h('span',{class:'pct',text:t('br_lb_tunnels')})),
      h('div',{class:'hint',text:t('br_lb_tunnels_hint')}),
      clientTuns.length?h('div',{class:'br-tun-pills'},clientTuns.map(tn=>{
        const on=!!(tn.bridge&&tn.bridge.name==='__lb__');
        const chk=h('input',{type:'checkbox',checked:on,onchange:()=>toggleTunnelOnLb(tn,chk.checked)});
        return h('label',{class:'br-tun-chip'+(on?' on':'')},chk,h('b',{text:tn.name}),h('span',{class:'lbl',text:on?'→ LB':(tn.bridge?('→ '+tn.bridge.name):'Direct')}));
      })):h('div',{class:'hint',text:t('br_bind_none')}));

    const poolBox=h('div',{class:'pc stack-sm'},
      h('div',{class:'pch'},ico('shield'),h('span',{class:'pct',text:t('br_lb_members')}),h('span',{class:'grow'}),h('button',{class:'btn xs',type:'button',onclick:()=>importBridgesModal(''),text:'+ '+t('br_add')})),
      h('div',{class:'hint',text:t('br_lb_members_hint')}),
      bs.length?h('div',{class:'stack-xs'},bs.map(b=>{
        const sw=h('input',{type:'checkbox',checked:b.in_lb!==false,onchange:()=>toggleBridgeInLb(b,sw.checked)});
        return h('div',{class:'br-prow'},
          sw,
          h('i',{class:'dot '+brDotCls(b.state||'down')}),
          h('b',{text:b.name}),
          h('span',{class:'br-kind',text:b.kind==='wireguard'?'WG':'OVPN'}),
          h('span',{class:'lbl mono',text:`P${b.prio??10} · W${b.weight??1}`}),
          h('span',{class:'grow'}),
          h('button',{class:'btn xs',type:'button',onclick:()=>bridgeOptionsModal(b),text:t('br_edit_short')}));
      })):h('div',{class:'hint',text:t('br_empty_title')}));

    // Right column: Compact LB settings with live strategy explanation
    const lbEn=h('input',{type:'checkbox',checked:!!lb.enabled});
    const lbMode=h('select',{},['fastest','latency','failover','rr','lc','weighted','aggregate'].map(k=>h('option',{value:k,text:t('br_lb_m_'+k)})));
    lbMode.value=lb.mode||'failover';
    const modeDesc=h('div',{class:'hint',text:t('br_lb_desc_'+(lb.mode||'failover'))});
    lbMode.addEventListener('change',()=>{modeDesc.textContent=t('br_lb_desc_'+lbMode.value)});
    const lbPort=h('input',{type:'number',min:'1024',max:'65535',value:String(lb.port||18100)});
    const lbSticky=h('input',{type:'checkbox',checked:!!lb.sticky});
    const lbKill=h('input',{type:'checkbox',checked:lb.kill_on_down!==false});
    const lbAtt=h('input',{type:'number',min:'1',max:'8',value:String(lb.attempts||3)});
    const lbDial=h('input',{type:'number',min:'1000',max:'30000',value:String(lb.dial_ms||8000)});
    const lbTot=h('input',{type:'number',min:'2000',max:'60000',value:String(lb.total_ms||20000)});
    const lbSave=h('button',{class:'btn pri sm',type:'button',text:t('br_lb_save'),onclick:async()=>{
      lbSave.disabled=true;
      try{
        await api('PUT','/api/bridges/lb',{
          enabled:lbEn.checked, mode:lbMode.value, port:+lbPort.value||18100,
          sticky:lbSticky.checked, kill_on_down:lbKill.checked,
          attempts:+lbAtt.value||3, dial_ms:+lbDial.value||8000, total_ms:+lbTot.value||20000
        });
        S.ov=await api('GET','/api/overview').catch(()=>S.ov);
        toast(t('saved'));showView();
      }catch(e){if(!e.handled)toast(e.message,1)}finally{lbSave.disabled=false}
    }});
    const lbTest=h('button',{class:'btn sm',type:'button',disabled:!lb.enabled,text:t('br_lb_verify'),onclick:async()=>{
      lbTest.disabled=true;lbTest.textContent=t('br_verifying');
      try{
        const r=await api('POST','/api/bridges/lb/test',{});
        toast(r.ok?(t('br_st_healthy')+(r.result&&r.result.ms?' · '+r.result.ms+' ms':'')):(fmtBrErr(r.result&&r.result.error)||t('br_st_down')),!r.ok);
        S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView();
      }catch(e){if(!e.handled)toast(e.message,1)}finally{lbTest.disabled=false;lbTest.textContent=t('br_lb_verify')}
    }});
    const errTxt=fmtBrErr(lb.error);
    const cfgBox=h('div',{class:'pc stack-sm'},
      h('div',{class:'pch'},ico('settings'),h('span',{class:'pct',text:t('br_lb_title')})),
      h('label',{class:'row'},lbEn,h('b',{text:t('br_lb_enable')})),
      h('div',{class:'two'},
        h('label',{class:'f'},h('span',{text:t('br_lb_mode')}),lbMode),
        h('label',{class:'f'},h('span',{text:t('br_lb_port')}),lbPort)),
      modeDesc,
      h('label',{class:'row'},lbSticky,h('span',{text:t('br_lb_sticky')})),
      h('label',{class:'row'},lbKill,h('span',{text:t('br_lb_kill')})),
      h('details',{class:'adv'},
        h('summary',{},h('span',{text:t('br_lb_adv')}),h('span',{class:'asub',text:`${lb.attempts||3}× · ${lb.dial_ms||8000}ms`})),
        h('div',{class:'adv-grid'},
          h('label',{class:'f'},h('span',{text:t('br_lb_attempts')}),lbAtt),
          h('label',{class:'f'},h('span',{text:t('br_lb_dial')}),lbDial),
          h('label',{class:'f'},h('span',{text:t('br_lb_total')}),lbTot))),
      lb.checked_at?bridgeChecksEl(lb):null,
      errTxt?h('div',{class:'br-note bad',text:errTxt}):null,
      h('div',{class:'row acts'},lbSave,lbTest));

    body=h('div',{class:'stack'},flow,h('div',{class:'br-lb-2col'},h('div',{class:'stack'},tunBox,poolBox),cfgBox));
  }else{
    // Tab 3: Monitoring & Usage
    const rtts=bs.map(b=>b.ms).filter(v=>typeof v==='number'&&v>0);
    const avgRtt=rtts.length?Math.round(rtts.reduce((a,b)=>a+b,0)/rtts.length)+' ms':'—';
    const totFails=bs.reduce((a,b)=>a+(b.fails||0),0);
    const kpi=(ic,lbl,val,sub)=>h('div',{class:'card br-kpi'},
      h('div',{class:'br-kpi-h'},ico(ic),h('span',{class:'lbl',text:lbl})),
      h('div',{class:'br-kpi-v mono ltr',text:val}),
      h('div',{class:'hint',text:sub}));
    const kpiRow=h('div',{class:'br-kpis'},
      kpi('bridges',t('br_kpi_active'),`${sum.healthy||0} / ${sum.total||0}`,`${t('br_st_degraded')}: ${sum.degraded||0} · ${t('br_st_down')}: ${sum.down||0}`),
      kpi('net',t('br_kpi_usage'),fmtB(totBytes),`↓ ${fmtB(sum.rx_bytes||0)} · ↑ ${fmtB(sum.tx_bytes||0)}`),
      kpi('tunnels',t('br_kpi_conns'),String(sum.active_conns||0),`${sum.total_conns||0} ${t('br_total_conns')}`),
      kpi('clock',t('br_avg_rtt'),avgRtt,`${totFails} ${t('br_fails')}`));

    const tblRows=bs.map(b=>{
      const st=b.state||'down';
      const bTot=(b.rx_bytes||0)+(b.tx_bytes||0);
      const pct=totBytes>0?Math.round(bTot*100/totBytes):0;
      const routeParts=[];
      if(b.in_lb!==false) routeParts.push(`LB (P${b.prio??10}·W${b.weight??1})`);
      if(b.bound_tunnels&&b.bound_tunnels.length) routeParts.push(...b.bound_tunnels);
      return h('tr',{},
        h('td',{},h('div',{class:'row'},h('b',{text:b.name}),h('span',{class:'br-kind',text:b.kind==='wireguard'?'WG':'OVPN'}))),
        h('td',{},h('span',{class:'pill sm '+brPillCls(st),text:t('br_st_'+st)+(b.ms?' · '+b.ms+'ms':'')})),
        h('td',{},bridgeChecksEl(b)),
        h('td',{class:'mono ltr'},fmtB(b.rx_bytes||0)+' ',h('span',{class:'lbl',text:'('+fmtR(b.rate_rx||0)+')'})),
        h('td',{class:'mono ltr'},fmtB(b.tx_bytes||0)+' ',h('span',{class:'lbl',text:'('+fmtR(b.rate_tx||0)+')'})),
        h('td',{class:'mono ltr'},`${b.active_conns||0}/${b.total_conns||0}`,totBytes>0?h('progress',{class:'br-meter br-meter-sm',max:'100',value:String(pct)}):null),
        h('td',{class:'lbl'},routeParts.join(' · ')||'—'));
    });
    const tbl=bs.length?h('div',{class:'pc br-tblwrap'},
      h('table',{class:'br-tbl'},
        h('thead',{},h('tr',{},
          h('th',{text:t('br_col_cfg')}),h('th',{text:t('br_col_status')}),h('th',{text:t('br_col_checks')}),
          h('th',{text:t('br_col_dl')}),h('th',{text:t('br_col_ul')}),h('th',{text:t('conns')}),h('th',{text:t('br_col_route')}))),
        h('tbody',{},tblRows))):h('div',{class:'pc hint',text:t('br_empty_title')});
    body=h('div',{class:'stack'},kpiRow,tbl);
  }

  m.replaceChildren(headBar,tabBar,body);
}
function uplinkOverview(o){
  const rows=(o.tunnels||[]).filter(x=>x.role==='client'&&(x.config||{}).uplink_mode==='split');
  if(!rows.length)return null;
  return pcard('net',t('upl_title'),null,rows.map(x=>{
    const u=x.uplink||{},sh=u.proxy_share_pct,have=sh!=null&&u.downlink_bytes_spoof>0;
    return h('div',{class:'kvr'},h('span',{class:'lbl',text:x.name+' · '+(u.uplink_connected?t('upl_up'):t('upl_down'))+' · ↻'+(u.uplink_reconnects??0)}),
      h('b',{dir:'ltr',text:(u.uplink_rtt_ms?u.uplink_rtt_ms+' ms':'—')+' · '+(have?sh.toFixed(1)+'%':'—')+(have&&sh>0?' · ≈'+Math.round(100/sh)+'×':'')}));
  }));
}
/* Inline Test & Speedtest card directly on each Tunnel page (state cached in S.sp across 3s refreshes) */
function tunnelSpeedCard(x){
  S.sp=S.sp||{};
  const st=S.sp[x.name]||(S.sp[x.name]={loaded:false,busy:false,results:[],defaultUrl:'',url:'',streams:4,msg:''});
  if(!st.loaded&&!st.loading&&x.role==='client'){
    st.loading=true;
    api('GET','/api/speedtest?name='+encodeURIComponent(x.name)).then(r=>{
      st.loaded=true;st.loading=false;st.results=r.results||[];st.defaultUrl=r.default_url||'';
      if(S.view==='tunnels'&&S.tun===x.name) showView();
    }).catch(()=>{st.loading=false});
  }
  const c=x.config||{}, isSplit=(x.role==='client'&&c.uplink_mode==='split');
  const headActs=h('div',{class:'row'},
    h('button',{class:'btn sm',type:'button',onclick:()=>testModal(x,true),text:t('tun_link_test')}),
    isSplit?h('button',{class:'btn sm',type:'button',onclick:()=>runUpTest(x.name),text:t('upl_test')}):null);
  if(x.role!=='client'){
    return pcard('health',t('tun_test_card'),headActs,h('div',{class:'hint',text:t('srv_test_hint')}));
  }
  const urlIn=h('input',{class:'mono',value:st.url,placeholder:st.defaultUrl||'https://speed.cloudflare.com/__down?bytes=50000000',autocomplete:'off',spellcheck:'false',autocapitalize:'off'});
  urlIn.addEventListener('input',()=>{st.url=urlIn.value});
  const strSel=h('select',{},[1,2,4,8].map(n=>h('option',{value:String(n),text:String(n)})));
  strSel.value=String(st.streams||4);
  strSel.addEventListener('change',()=>{st.streams=+strSel.value||4});
  const runBtn=h('button',{class:'btn pri sm',type:'button',disabled:st.busy,text:st.busy?t('sp_running'):t('sp_run'),onclick:async()=>{
    st.busy=true;st.msg='';showView();
    try{
      const r=await api('POST','/api/speedtest',{name:x.name,url:(st.url||'').trim(),streams:st.streams||4,seconds:8});
      if(!r.success) st.msg=r.error||t('sp_fail');
      const g=await api('GET','/api/speedtest?name='+encodeURIComponent(x.name));
      st.results=g.results||[];st.defaultUrl=g.default_url||st.defaultUrl;
    }catch(e){if(!e.handled)st.msg=e.message}
    finally{st.busy=false;showView()}
  }});
  const clrBtn=h('button',{class:'btn sm',type:'button',disabled:st.busy||!st.results.length,text:t('sp_clear'),onclick:async()=>{
    try{await api('POST','/api/speedtest/clear',{name:x.name});st.results=[];st.msg='';showView()}catch(e){if(!e.handled)toast(e.message,1)}
  }});
  const okList=st.results.filter(r=>r.success);
  const lastOk=okList.length?okList[okList.length-1]:null;
  const rows=st.results.length?st.results.slice(-5).reverse().map(r=>h('div',{class:'sprow'},
    h('span',{class:'lbl',text:new Date(r.ts*1000).toLocaleString()}),
    h('b',{text:r.success?r.mbps.toFixed(1)+' Mbps':'—'}),
    h('span',{class:'lbl',text:r.ttfb_ms!=null?t('sp_ttfb')+' '+Math.round(r.ttfb_ms)+' ms':''}),
    h('span',{class:'pill sm '+(r.success?'ok':'bad'),title:r.error||'',text:(r.ok_streams||0)+'/'+r.streams+' '+(r.success?t('sp_ok'):t('sp_fail'))})
  )):[h('div',{class:'hint',text:t('sp_none')})];
  return pcard('health',t('tun_test_card'),headActs,
    h('div',{class:'hint',text:t('sp_hint')}),
    h('div',{class:'two'},
      h('label',{class:'f'},h('span',{text:t('sp_url')}),urlIn),
      h('label',{class:'f'},h('span',{text:t('sp_streams')}),strSel)),
    h('div',{class:'row'},runBtn,clrBtn,lastOk?h('span',{class:'pill sm ok mono ltr',text:lastOk.mbps.toFixed(1)+' Mbps'+(lastOk.ttfb_ms!=null?' · '+Math.round(lastOk.ttfb_ms)+'ms':'')}):null),
    st.msg?h('div',{class:'err',text:st.msg}):null,
    okList.length>1?h('div',{class:'chartwrap'},miniChart(okList.map(r=>r.mbps),{fmt:v=>v.toFixed(1)+' Mbps'})):null,
    h('div',{class:'sphist'},rows));
}
/* ════════════════════════ TUNNEL DETAIL PAGE ════════════════════════ */
function tunnelPage(x){
  const c=x.config||{},l5=x.log5||{info:0,warn:0,error:0},hs=x.history||{},nt=x.net_totals||{};
  const known=x.traffic_src&&x.traffic_src!=='none';
  const busy=(S.pending||{})[x.name];
  const acts=[
    h('button',{class:'btn sm',disabled:!!busy,onclick:()=>act(x.name,x.active==='active'?'restart':'start'),text:busy&&busy!=='stop'?t('working'):(x.active==='active'?t('restart'):t('start'))}),
    x.active==='active'&&h('button',{class:'btn sm',disabled:!!busy,onclick:()=>act(x.name,'stop'),text:busy==='stop'?t('working'):t('stop')}),
    h('button',{class:'btn sm',onclick:()=>{S.logs.name=x.name;S.view='logs';renderShell()},text:t('logs')}),
    h('button',{class:'btn sm',onclick:()=>formModal('edit',x),text:t('edit')}),
    h('button',{class:'btn sm',onclick:()=>linkModal(x),text:t('link')}),
    h('button',{class:'btn sm',onclick:()=>metaModal(x),text:t('tm_edit')}),
    h('button',{class:'btn sm',onclick:()=>keyModal(x),text:t('key')}),
    h('button',{class:'btn sm',onclick:()=>testModal(x),text:t('test')}),
    x.name!=='main'&&h('button',{class:'btn sm dng',onclick:()=>del(x),text:t('del')})];
  const addr=`${c.real_ip||'?'} ⇄ ${c.peer_real_ip||'?'}  ·  ${(c.transport||'spoof')==='tcp'?'TCP':'UDP '+(c.data_port||'?')+' · ICMP '+(c.icmp_id??'?')}`;
  const kvr=(k,v)=>h('div',{class:'kvr'},h('span',{class:'lbl',text:k}),typeof v==='object'&&v&&v.nodeType?v:h('b',{text:v}));
  const sock=x.role==='client'?h('span',{class:'v'},'127.0.0.1:'+(c.socks5_port||'?'),h('button',{class:'btn xs',title:t('socks_edit'),onclick:()=>socksModal(x),text:'✎'})):null;
  const q=x.arq||{};
  const sess=h('div',{class:'pc sessc'},
    h('div',{class:'pch'},ico('tunnels'),h('span',{class:'pct',text:t('conn_stats')}),h('span',{class:'grow'}),x.role==='client'&&x.socks_conns!=null?h('span',{class:'tag',title:t('conn_local'),text:t('conn_local')+' '+x.socks_conns}):null),
    h('div',{class:'bigv'},h('span',{class:'n',text:known||x.role!=='client'?String(x.conns??0):'—'})),
    h('div',{class:'lbl subl',text:t('tun_sessions')}),
    chartStats(hs.conns),
    h('div',{class:'chartwrap'},miniChart(hs.conns,{cls:'grn'})));
  return h('div',{class:'tpage'},
    h('div',{class:'pc headc'},
      h('div',{class:'hl'},h('div',{class:'row'},h('b',{class:'tn',text:x.name}),tmChip(x),h('span',{class:'tag',text:t(x.role)}),pill(tunState(x)),
          h('span',{class:'lbl'},t('uptime')+' '+fmtD(x.uptime)+' · '+t('restarts')+' '+(x.restarts??0)),
          x.uptime24!=null&&h('span',{class:'pill sm '+(x.uptime24>=90?'ok':x.uptime24>=80?'warn':'bad'),title:t('h_up24'),text:t('up24')+' '+x.uptime24+'%'})),
        h('div',{class:'lbl mono addr',text:addr}),(x.tmeta&&x.tmeta.note)&&h('div',{class:'tnote',text:x.tmeta.note}),linkBox(x),
        x.listening===false&&x.active==='active'&&h('div',{class:'pill bad sm',text:t('not_listening')})),
      h('div',{class:'acts2'},acts)),
    h('div',{class:'statgrid'},
      bigStat('net',t('rtt'),q.srtt_ms!=null?String(Math.round(q.srtt_ms)):'—','ms',q.rttvar_ms!=null?t('ag_jitter')+' '+Math.round(q.rttvar_ms)+' ms':'',hs.srtt,v=>Math.round(v)+' ms'),
      bigStat('restart',t('ag_retx'),q.retx_pct!=null?q.retx_pct.toFixed(1):'—','%',(q.gave_up!=null?t('ag_gaveup')+' '+q.gave_up:''),hs.retx,v=>v.toFixed(1)+'%','grn'),
      bigStat('cpu',t('cpu'),String(x.cpu??0),'%','',hs.cpu,v=>v.toFixed(0)+'%'),
      bigStat('ram',t('rss'),fmtB(x.rss),'','',hs.rss,v=>fmtB(v))),
    h('div',{class:'duo'},
      speedCard(t('traffic'),known?t('tun_payload'):t('nocore'),known?fmtR(x.tx):'—',known?fmtR(x.rx):'—',hs.tx,hs.rx,fmtB(nt.tx||0),fmtB(nt.rx||0),null),
      sess),
    bridgeCard(x),
    uplinkCard(x),
    tunnelSpeedCard(x),
    reverseCard(x),
    h('div',{class:'duo'},
      h('div',{class:'pc agentc'},agentBox(x)),
      pcard('settings',t('details'),null,
        kvr(t('f_addr'),addr),
        x.role==='client'?kvr('SOCKS5',sock):kvr(t('f_tun'),String(c.tunnel_count??'')),
        kvr(t('uptime'),fmtD(x.uptime)),
        kvr(t('restarts'),String(x.restarts??0)),
        kvr('log 5m',`${l5.info} / ${l5.warn} / ${l5.error}`),
        kvr(t('last_est'),x.last_established?fmtD(S.ov.now-x.last_established)+' '+t('ago'):t('never')))));
}
/* ════════════════════════ TUNNELS LIST PAGE ════════════════════════ */
function viewTunnels(m){
  const o=S.ov,names=o.tunnels.map(x=>x.name);
  if(!names.includes(S.tun))S.tun=names[0];
  const x=o.tunnels.find(y=>y.name===S.tun);
  const tabs=h('div',{class:'seg'},o.tunnels.map(y=>h('button',{class:y.name===S.tun?'on':'',onclick:()=>{S.tun=y.name;showView()}},h('i',{class:'dot '+({active:'ok',pending:'warn'}[tunState(y)]||'bad')}),h('span',{text:y.name}),(y.tmeta&&y.tmeta.label)&&h('span',{class:'mc-dot mc-'+(y.tmeta.color||'none'),title:y.tmeta.label}))));
  m.replaceChildren(
    h('div',{class:'toolbar tsel'},tabs,h('span',{class:'grow'}),
      h('button',{class:'btn pri',onclick:async()=>{try{const mm=await api('GET','/api/meta');if(mm&&mm.defaults)S.meta.defaults=mm.defaults}catch(e){}formModal('create')}},ico('plus'),h('span',{text:t('create')})),
      h('button',{class:'btn',onclick:()=>wizardModal(),text:t('wz_btn')})),
    x?tunnelPage(x):h('div',{class:'pc',text:t('no_tunnels')}));
}
/* Field definitions for the create/edit tunnel form */
function fieldDefs(role){
  const me=t(role),peer=t(role==='client'?'server':'client');
  return [
   {sec:'sec_general'},
   {k:'name',l:t('f_name'),create:true},
   {k:'transport',l:t('f_transport'),hint:t('h_transport'),opts:[['spoof','UDP + ICMP (spoofed)'],['tcp','TCP (standard)']]},
   {sec:'sec_addr'},
   {k:'real_ip',l:`${t('f_real')} (${me})`},{k:'peer_real_ip',l:`${t('f_real')} (${peer})`},
   {k:'spoofed_ip',l:`${t('f_spoof')} (${me})`},{k:'peer_spoofed_ip',l:`${t('f_spoof')} (${peer})`},
   {k:'spoofed_ip_pool',l:t('f_pool'),list:true},
   {k:'allowed_peers',l:t('f_peerpool'),list:true,hint:t('h_peerpool')},
   {sec:'sec_port'},
   {k:'data_port',l:t('f_port')},{k:'icmp_id',l:t('f_icmp')},{k:'interface',l:t('f_iface'),select:true},
   role==='client'&&{k:'socks5_port',l:t('f_socks')},
   {sec:'sec_perf'},
   {k:'mtu',l:t('f_mtu')},{k:'initial_cwnd',l:t('f_cwnd')},
   {k:'max_retries',l:t('f_retries'),hint:t('h_retries')},{k:'rto_min_ms',l:t('f_rto'),hint:t('h_rto')},{k:'reorder_tolerance_ms',l:t('f_reorder'),hint:t('h_reorder')},{k:'loss_decrease_pct',l:t('f_lossdec'),hint:t('h_lossdec')},
   {k:'tunnel_count',l:t('f_tun')},
   role==='client'&&{sec:'sec_uplink'},
   role==='client'&&{k:'uplink_mode',l:t('f_uplink'),hint:t('h_uplink'),opts:[['direct',t('up_direct')],['split',t('up_split')]]},
   role==='client'&&{k:'uplink_proxy',l:t('f_upproxy'),hint:t('h_upproxy'),cond:true},
   role==='client'&&{k:'uplink_port',l:t('f_upsport'),hint:t('h_upsport'),cond:true},
   role==='client'&&{k:'uplink_proxy_user',l:t('f_upuser'),cond:true},
   role==='client'&&{k:'uplink_proxy_pass',l:t('f_uppass'),hint:t('h_uppass_opt'),cond:true},
   role==='client'&&{k:'uplink_conns',l:t('f_upconns'),cond:true},
   role==='client'&&{k:'uplink_ack_every',l:t('f_upack'),hint:t('h_upack'),cond:true},
   role==='server'&&{sec:'sec_uplink_srv'},
   role==='server'&&{k:'uplink_listen',l:t('f_uplisten'),opts:[['false',t('up_off')],['true',t('up_on')]]},
   role==='server'&&{k:'uplink_port',l:t('f_upport'),hint:t('h_upport')},
   role==='server'&&{sec:'sec_rev_srv'},
   role==='server'&&{k:'reverse_socks_listen',l:t('f_revlisten'),hint:t('h_revlisten')},
   role==='server'&&{k:'reverse_socks_user',l:t('f_revuser')},
   role==='server'&&{k:'reverse_socks_pass',l:t('f_revpass'),hint:t('h_uppass')},
   role==='server'&&{k:'reverse_socks_public',l:t('f_revpublic'),hint:t('h_revpublic'),opts:[['false',t('up_off')],['true',t('up_on')]]},
   role==='client'&&{sec:'sec_rev_cli'},
   role==='client'&&{k:'reverse_allow',l:t('f_revallow'),hint:t('h_revallow')},
   {sec:'sec_rel'},
   {k:'auto_restart',l:t('f_autorestart'),hint:t('h_autorestart'),opts:[['on-failure',t('ar_fail')],['always',t('ar_always')],['no',t('ar_no')]]},
   {k:'restart_sec',l:t('f_restartsec')},{k:'periodic_restart_h',l:t('f_periodic'),hint:t('h_periodic')},
   {sec:'sec_sec'},
   {k:'pre_shared_key',l:t('f_key'),key:true}
  ].filter(Boolean);
}
/* SOCKS5 port change modal (client tunnels) */
function socksModal(x){
  const cur=(x.config||{}).socks5_port||1080;
  const inp=h('input',{value:cur,inputmode:'numeric'});
  const err=h('div',{class:'err'});
  const save=h('button',{class:'btn pri',text:t('apply'),onclick:async()=>{
    err.textContent='';
    const v=+inp.value;
    if(!(Number.isInteger(v)&&v>=1024&&v<=65535)){err.textContent=t('f_socks')+': 1024-65535';return}
    if(v===cur){closeModal();return}
    try{await api('PUT','/api/tunnels/'+x.name,{socks5_port:v});toast(t('saved'));closeModal();S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView()}
    catch(e){if(!e.handled){err.textContent=(e.data&&e.data.errors&&e.data.errors.socks5_port)?e.data.errors.socks5_port:e.message}}
  }});
  openModal([h('h3',{text:t('f_socks')+' · '+x.name}),
    h('div',{class:'hint',text:t('socks_hint')}),
    h('label',{class:'f'},h('span',{text:t('f_socks')}),inp),err,
    h('div',{class:'row'},save,h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
  setTimeout(()=>{inp.focus();inp.select()},50);
}
/* ════ CREATE / EDIT TUNNEL FORM MODAL (NeoTunnel-inspired progressive disclosure & 3-way uplink picker) ════ */
function formModal(mode,x,prefill){
  const role=S.meta.role,defs=fieldDefs(role),d=S.meta.defaults,cfg=(x&&x.config)||{},inputs={},errs={};
  const init=k=>{
    if(prefill&&prefill[k]!=null) return Array.isArray(prefill[k])?prefill[k].join(','):String(prefill[k]);
    if(mode==='edit'){const v=cfg[k];return Array.isArray(v)?v.join(','):(v==null?(k.startsWith('uplink_')&&k in d?String(d[k]):''):String(v))}
    if(k==='real_ip') return S.meta.detect_ip||''; if(k in d) return String(d[k]); if(k==='interface') return 'auto'; return '';
  };
  const ADV_SECS=new Set(['sec_perf','sec_rel']);
  let inAdv=false;
  const rows=[],advRows=[];
  for(const f of defs){
    if(f.sec){
      inAdv=ADV_SECS.has(f.sec);
      (inAdv?advRows:rows).push(h('div',{class:'fsec',text:t(f.sec)}));
      continue;
    }
    if(f.create&&mode==='edit') continue;
    let inp;
    if(f.opts){inp=h('select',{},f.opts.map(o=>h('option',{value:o[0],text:o[1]})));inp.value=init(f.k)||f.opts[0][0];if(![...inp.options].some(o=>o.value===inp.value))inp.value=f.opts[0][0]}
    else if(f.select){inp=h('select',{},h('option',{value:'auto',text:t('auto')}),S.meta.ifaces.map(i=>h('option',{value:i,text:i})));inp.value=init(f.k)||'auto';if(![...inp.options].some(o=>o.value===inp.value))inp.add(new Option(inp.value,inp.value)),inp.value=init(f.k)}
    else inp=h('input',{value:mode==='edit'&&f.key?'':init(f.k),autocomplete:'off',spellcheck:'false',class:'mono'});
    inputs[f.k]=inp;errs[f.k]=h('div',{class:'err'});
    const fieldEl=h('label',{class:'f'},h('span',{text:f.l}),f.key?h('div',{class:'row'},inp,h('button',{class:'btn sm',type:'button',onclick:async()=>{inp.value=(await api('POST','/api/keygen',{})).key},text:t('gen')})):inp,f.hint&&h('div',{class:'hint',text:f.hint}),errs[f.k]);
    (inAdv?advRows:rows).push(fieldEl);
  }
  if(advRows.length){
    rows.push(h('details',{class:'adv'},
      h('summary',{},h('span',{text:t('adv_tuning')}),h('span',{class:'asub',text:t('adv_tuning_sub')})),
      h('div',{class:'adv-grid'},advRows)));
  }
  const upMode=inputs.uplink_mode;
  let uplinkChoices=null;
  let clearPwChk=null;
  let clearPwRow=null;
  let quickProxyRow=null;
  let pickedMode='direct';
  if(upMode){
    pickedMode=(x&&x.bridge&&upMode.value==='split')?'bridge':(upMode.value==='split'?'split':'direct');
    const mkChoice=(val,title,desc,feat)=>{
      const btn=h('button',{type:'button',class:'choice'+(feat?' br-feat':'')},
        h('div',{class:'ct',text:title}),
        h('div',{class:'cd',text:desc}));
      btn.addEventListener('click',()=>{
        if(val==='bridge'){
          if(mode==='edit'&&x){closeModal();bridgeModal(x);return}
          upMode.value='split';
          pickedMode='split';
        }else{
          upMode.value=val;
          pickedMode=val;
        }
        syncUp();
      });
      btn._val=val;
      return btn;
    };
    const cDirect=mkChoice('direct',t('up_direct'),t('up_direct_desc'),false);
    const cSplit=mkChoice('split',t('up_split'),t('up_split_desc'),false);
    const cBridge=mode==='edit'&&x?mkChoice('bridge',t('up_bridge'),t('up_bridge_desc'),true):null;
    uplinkChoices=h('div',{class:'choices'},cDirect,cSplit,cBridge);
    const upLabel=upMode.closest('label');
    if(upLabel){
      const idx=rows.indexOf(upLabel);
      if(idx>=0) rows.splice(idx,0,uplinkChoices);
      upLabel.hidden=true;
    }
    const otherTuns=((S.ov&&S.ov.tunnels)||[]).filter(o=>o.role==='client'&&(o.config||{}).socks5_port&&(!x||o.name!==x.name));
    if(otherTuns.length&&inputs.uplink_proxy){
      const pxLabel=inputs.uplink_proxy.closest('label');
      quickProxyRow=h('div',{class:'quick-row'},h('span',{class:'lbl',text:t('tun_quick_proxy')}),
        otherTuns.map(o=>h('button',{class:'btn xs mono ltr',type:'button',text:`${o.name} (127.0.0.1:${o.config.socks5_port})`,onclick:()=>{
          inputs.uplink_proxy.value='127.0.0.1:'+o.config.socks5_port;
          if(inputs.uplink_proxy_user) inputs.uplink_proxy_user.value='';
          if(inputs.uplink_proxy_pass) inputs.uplink_proxy_pass.value='';
          if(clearPwChk) clearPwChk.checked=true;
          upMode.value='split';pickedMode='split';syncUp();
        }})));
      if(pxLabel) pxLabel.append(quickProxyRow);
    }
    if(cfg.has_proxy_pass&&inputs.uplink_proxy_pass){
      clearPwChk=h('input',{type:'checkbox'});
      clearPwRow=h('div',{class:'clr-row'},clearPwChk,h('span',{text:t('clear_proxy_pass'),onclick:()=>{clearPwChk.checked=!clearPwChk.checked}}));
      const pwLabel=inputs.uplink_proxy_pass.closest('label');
      if(pwLabel) pwLabel.append(clearPwRow);
    }
    const syncUp=()=>{
      const isSplit=(pickedMode!=='direct');
      upMode.value=isSplit?'split':'direct';
      cDirect.classList.toggle('on',pickedMode==='direct');
      cSplit.classList.toggle('on',pickedMode==='split');
      if(cBridge) cBridge.classList.toggle('on',pickedMode==='bridge');
      for(const f of defs){if(f&&f.cond&&inputs[f.k]){const lb=inputs[f.k].closest('label');if(lb)lb.hidden=!isSplit}}
    };
    upMode.addEventListener('change',()=>{pickedMode=(upMode.value==='split'?'split':'direct');syncUp()});syncUp();
  }
  const noAutofill=el=>{if(!el)return;el.setAttribute('data-lpignore','true');el.setAttribute('autocomplete','new-password');el.readOnly=true;const u=()=>{el.readOnly=false};el.addEventListener('focus',u,{once:true});el.addEventListener('pointerdown',u,{once:true})};
  noAutofill(inputs.uplink_proxy_user);
  noAutofill(inputs.pre_shared_key);
  if(inputs.uplink_proxy_pass){const pw=inputs.uplink_proxy_pass;pw.type='password';noAutofill(pw);if(cfg.has_proxy_pass)pw.placeholder='••••••••'}
  if(inputs.reverse_socks_pass){const pw=inputs.reverse_socks_pass;pw.type='password';noAutofill(pw);if(cfg.has_reverse_pass)pw.placeholder='••••••••'}
  const globalErr=h('div',{class:'err'});
  const save=h('button',{class:'btn pri',text:t('save')});
  const PW_KEYS=new Set(['uplink_proxy_pass','reverse_socks_pass']);
  save.addEventListener('click',async()=>{
    const data={};for(const f of defs){if(f.sec||(f.create&&mode==='edit'))continue;const raw=inputs[f.k].value;data[f.k]=PW_KEYS.has(f.k)?raw:raw.trim()}
    if(upMode){
      data.uplink_mode=(pickedMode==='direct')?'direct':'split';
      data.unbind_bridge=(pickedMode!=='bridge');
    }
    if(clearPwChk&&clearPwChk.checked){data.clear_proxy_pass=true;data.uplink_proxy_pass=''}
    for(const k in errs) errs[k].textContent='';globalErr.textContent='';save.disabled=true;
    try{
      const r=mode==='edit'?await api('PUT','/api/tunnels/'+x.name,data):await api('POST','/api/tunnels',data);
      closeModal();toast(t(mode==='edit'?'saved':'created')+(r.warnings&&r.warnings.length?' - '+r.warnings.join('; '):''));
      if(mode==='create'&&r.link) keyModal({name:r.name,role},r);
      S.ov=await api('GET','/api/overview');showView();
    }catch(e){
      if(e.handled)return;
      const er=(e.data&&e.data.errors)||{};
      let firstEl=null;
      for(const k in er){
        if(errs[k]){
          errs[k].textContent=er[k];
          const det=errs[k].closest('details');if(det) det.open=true;
          if(!firstEl) firstEl=errs[k];
        }
      }
      const errSummary=Object.entries(er).map(([k,v])=>k+': '+v).join(' · ');
      globalErr.textContent=errSummary?(e.message+' — '+errSummary):e.message;
      toast(globalErr.textContent,1);
      if(firstEl&&firstEl.scrollIntoView) firstEl.scrollIntoView({behavior:'smooth',block:'center'});
    }finally{save.disabled=false}
  });
  openModal([h('h3',{text:mode==='edit'?`${t('edit')}: ${x.name}`:t('create')}),h('div',{class:'two'},rows),globalErr,h('div',{class:'row'},save,h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
}
/* Pre-shared-key reveal view */
function keyView(r){
  return [h('div',{class:'lbl',text:t('f_key')}),h('div',{class:'copy mono',text:r.key}),h('div',{class:'row'},h('button',{class:'btn sm',onclick:()=>copy(r.key),text:t('copy')}),h('span',{class:'lbl',text:`${t('fp')}: ${r.fp}`})),
    h('div',{class:'lbl',text:'Link'}),h('div',{class:'copy mono',text:r.link}),h('div',{class:'row'},h('button',{class:'btn sm',onclick:()=>copy(r.link),text:t('copy')})),
    h('div',{class:'hint',text:t('link_hint')}),h('div',{class:'hint',text:t('note_key')})];
}
/* Setup-link reveal modal */
async function linkModal(x){
  let r; try{ r=await api('GET','/api/tunnels/'+x.name+'/link'); }catch(e){ if(!e.handled)toast(e.message,1); return; }
  openModal([h('h3',{text:t('link')+': '+x.name}),
    h('div',{class:'hint',text:t('link_hint')}),
    h('div',{class:'copy mono',text:r.link}),
    h('div',{class:'hint',text:t('fp')+': '+(r.fp||'?')}),
    h('div',{class:'row'},
      h('button',{class:'btn pri',text:t('copy'),onclick:()=>copy(r.link)}),
      h('button',{class:'btn',onclick:closeModal,text:t('close')}))]);
}
/* Key reveal modal (re-auth with password) */
function keyModal(x,known){
  if(known&&known.key) return openModal([h('h3',{text:`${t('key')}: ${x.name}`}),keyView(known),h('button',{class:'btn',onclick:closeModal,text:t('close')})]);
  const pw=h('input',{type:'password'}),err=h('div',{class:'err'}),out=h('div',{});
  const go=async()=>{try{const r=await api('POST',`/api/tunnels/${x.name}/secret`,{password:pw.value});pw.value='';fill(out,keyView(r))}catch(e){if(!e.handled)err.textContent=e.message}};
  pw.addEventListener('keydown',e=>{if(e.key==='Enter')go()});
  openModal([h('h3',{text:`${t('key')}: ${x.name}`}),h('label',{class:'f'},h('span',{text:t('pw_confirm')}),pw),err,out,h('div',{class:'row'},h('button',{class:'btn pri',onclick:go,text:t('reveal')}),h('button',{class:'btn',onclick:closeModal,text:t('close')}))]);
  pw.focus();
}
/* Link test modal */
function testModal(x,auto){
  const client=x.role==='client';
  const host=h('input',{value:'example.com',class:'mono'}),port=h('input',{value:'80',class:'mono'}),out=h('div',{});
  const go=async()=>{
    out.replaceChildren(h('div',{class:'lbl',text:t('running')+(client?' (~20s)':' (10s)')}));
    try{
      const r=await api('POST',`/api/tunnels/${x.name}/test`,{host:host.value,port:port.value,secs:10});
      const sym=v=>v===true?'✓':v===false?'✕':'i',cls=v=>v===true?'ok':v===false?'fail':'info';
      out.replaceChildren(
        h('div',{class:'pill '+({ok:'ok',warn:'warn',fail:'bad'}[r.verdict]),text:r.summary}),
        ...r.steps.map(z=>h('div',{class:'chk'},h('div',{class:'i '+cls(z.ok),text:sym(z.ok)}),h('div',{},h('div',{text:z.title}),z.detail&&h('div',{class:'hint',text:z.detail})))));
    }catch(e){if(!e.handled)out.replaceChildren(h('div',{class:'err',text:e.message}))}
  };
  openModal([h('h3',{text:`${t('test')}: ${x.name}`}),
    client?h('div',{class:'two'},h('label',{class:'f'},h('span',{text:t('host')}),host),h('label',{class:'f'},h('span',{text:t('port')}),port)):h('div',{class:'hint',text:t('srv_test_hint')}),
    h('div',{class:'row'},h('button',{class:'btn pri',onclick:go,text:t('run')}),h('button',{class:'btn',onclick:closeModal,text:t('close')})),out]);
  if(auto)go();
}

/* ---------- logs ---------- */
/* ════════════════════════ LOGS PAGE ════════════════════════ */
async function viewLogs(m){
  if(!S.ov){m.replaceChildren(skelLogs());S.ov=await api('GET','/api/overview').catch(()=>S.ov)}
  else api('GET','/api/overview').then(o=>{S.ov=o}).catch(()=>{});
  const names=((S.ov&&S.ov.tunnels)||[]).map(x=>x.name);
  if(!names.includes(S.logs.name)) S.logs.name=names[0]||'';
  const pane=h('pre',{class:'log mono'});
  const sel=h('select',{},names.map(n=>h('option',{value:n,text:n})));sel.value=S.logs.name;
  const lvl=h('select',{},['','INFO','WARN','ERROR','DEBUG'].map(v=>h('option',{value:v,text:v||'ALL'})));lvl.value=S.logs.level;
  const q=h('input',{value:S.logs.q,placeholder:t('search'),class:'mono'});
  const n=h('select',{},[100,300,1000].map(v=>h('option',{value:v,text:v})));n.value=S.logs.n;
  const auto=h('input',{type:'checkbox',checked:S.logs.auto});
  const load=async()=>{
    if(!S.logs.name) return;
    try{
      const r=await api('GET',`/api/tunnels/${S.logs.name}/logs?n=${S.logs.n}&level=${S.logs.level}&q=${encodeURIComponent(S.logs.q)}`);
      const atBottom=pane.scrollTop+pane.clientHeight>=pane.scrollHeight-30;
      pane.replaceChildren(...r.rows.map(x=>h('div',{class:'lv-'+x.level},h('span',{class:'t',text:fmtT(x.ts)+' '}),x.msg)));
      if(atBottom) pane.scrollTop=pane.scrollHeight;
    }catch(e){}
  };
  const upd=()=>{S.logs.name=sel.value;S.logs.level=lvl.value;S.logs.q=q.value;S.logs.n=+n.value;S.logs.auto=auto.checked;load()};
  [sel,lvl,n,auto].forEach(e=>e.addEventListener('change',upd));q.addEventListener('input',()=>{clearTimeout(q._t);q._t=setTimeout(upd,300)});
  const fl=(k,el)=>h('label',{class:'f'},h('span',{text:t(k)}),el);
  m.replaceChildren(
    h('div',{class:'card logcard'},
      h('div',{class:'logbar'},fl('tunnels',sel),fl('level',lvl),h('label',{class:'f grow'},h('span',{text:t('search')}),q),fl('lines',n),
        h('label',{class:'row logauto'},auto,h('span',{text:t('auto_refresh')}))),
      pane),
    h('h3',{class:'sect',text:t('events')}),h('div',{class:'card'},evList((S.ov&&S.ov.events)||[])));
  await load();pane.scrollTop=pane.scrollHeight;
  S.logTimer=setInterval(()=>{if(S.logs.auto&&!S.modal)load()},2000);
}

/* ---------- health ---------- */
/* ════════════════════════ HEALTH PAGE ════════════════════════ */
function viewHealth(m){
  const sev={ok:'✓',warn:'!',fail:'✕',info:'i'};
  const sum=h('div',{class:'row'}),list=h('div',{});
  const btn=h('button',{class:'btn pri',text:t('run')});
  const run=async()=>{btn.disabled=true;list.replaceChildren(h('div',{class:'lbl',text:t('running')}));
    try{const r=await api('GET','/api/health'),c={ok:0,warn:0,fail:0};r.checks.forEach(x=>{if(c[x.level]!=null)c[x.level]++});
      sum.replaceChildren(h('span',{class:'pill '+(c.fail?'bad':'ok'),text:c.fail+' ✕'}),h('span',{class:'pill warn',text:c.warn+' !'}),h('span',{class:'pill ok',text:c.ok+' ✓'}));
      list.replaceChildren(...r.checks.map(x=>h('div',{class:'chk'},h('div',{class:'i '+x.level,text:sev[x.level]||'i'}),h('div',{class:'ctext'},h('div',{text:chkText(x).title}),chkText(x).hint&&h('div',{class:'hint',text:chkText(x).hint})))))}
    catch(e){if(!e.handled)list.replaceChildren(h('div',{class:'err',text:e.message}))}
    finally{btn.disabled=false}};
  btn.addEventListener('click',run);
  m.replaceChildren(h('div',{class:'card'},h('div',{class:'row cardhead'},h('b',{text:t('health')}),sum,h('span',{class:'grow'}),btn),list));run();
}

/* ---------- diagnose (tunnel doctor) ---------- */
/* ════ DIAGNOSE PAGE — "the tunnel doctor" ════ */
function viewDiagnose(m){
  const sev={ok:'\u2713',warn:'!',fail:'\u2715',info:'i'};
  const link=h('input',{class:'mono',placeholder:'shadowsplit://\u2026',autocapitalize:'off',autocomplete:'off',spellcheck:'false'});
  const out=h('div',{class:'card'});
  const tnames=(S.ov&&S.ov.tunnels||[]).map(x=>x.name); if(!tnames.length) tnames.push('main');
  const tsel=h('select',{},tnames.map(n=>h('option',{value:n,text:n})));
  const run=async()=>{
    out.replaceChildren(h('div',{class:'lbl',text:t('running')}));
    try{
      const r=await api('POST','/api/diagnose',{name:tsel.value||'main',link:(link.value||'').trim()});
      const s=r.summary||{};
      const head=h('div',{class:'dhead'},
        h('span',{class:'pill '+(s.fail?'bad':s.warn?'warn':'ok'),text:(s.fail||0)+' \u2715'}),
        h('span',{class:'pill warn',text:(s.warn||0)+' !'}),
        h('span',{class:'pill ok',text:(s.ok||0)+' \u2713'}));
      const rows=(r.findings||[]).map(c=>h('div',{class:'chk'},
        h('div',{class:'i '+c.level,text:sev[c.level]||'i'}),
        h('div',{class:'ctext'},
          h('div',{class:'row'},h('span',{text:c.title}),c.field&&h('span',{class:'tag',text:c.field})),
          c.detail&&h('div',{class:'hint',text:c.detail}),
          c.fix&&h('div',{class:'hint fix',text:'\u2192 '+c.fix}))));
      out.replaceChildren(head,...rows);
    }catch(e){if(!e.handled)out.replaceChildren(h('div',{class:'err',text:e.message}))}
  };
  const mout=h('div',{class:'hint'}),vout=h('div',{class:'hint'});
  const mtu=async()=>{
    mout.textContent=t('running');
    const nm=tsel.value||'main';
    try{
      const r=await api('POST','/api/mtu',{name:nm});
      mout.replaceChildren(
        h('div',{},t('mtu_path')+': '+r.path_mtu+'  \u00b7  '+t('mtu_rec')+': '+r.recommended_mtu+'  \u00b7  '+t('mtu_cur')+': '+(r.current_mtu||'-')),
        h('div',{class:'row'},h('button',{class:'btn sm',text:t('mtu_apply'),onclick:async()=>{try{await api('PUT','/api/tunnels/'+nm,{mtu:r.recommended_mtu});toast(t('saved'))}catch(e){if(!e.handled)toast(e.message,1)}}}),
          ((((S.ov&&S.ov.tunnels)||[]).find(y=>y.name===nm)||{}).role==='client')&&h('button',{class:'btn sm pri',text:t('mv_apply'),title:t('mv_hint'),onclick:()=>mtuVerify(nm,r.recommended_mtu,vout)})),
        h('div',{class:'hint',text:t('mv_hint')}),vout);
    }catch(e){if(!e.handled)mout.textContent=e.message}
  };
  m.replaceChildren(
    h('div',{class:'card'},
      h('b',{text:t('diag_title')}),
      h('div',{class:'hint',text:t('diag_hint')}),
      h('div',{class:'row'},h('span',{class:'lbl',text:t('diag_for')}),tsel),
      h('label',{class:'f'},h('span',{text:t('peer_link')}),link),
      h('div',{class:'row'},
        h('button',{class:'btn pri',onclick:run,text:t('run_diag')}),
        h('button',{class:'btn',onclick:mtu,text:t('mtu_test')}),
        h('button',{class:'btn',text:t('dg_dl'),title:t('dg_hint'),onclick:async()=>{try{const r=await api('GET','/api/diagnostics');saveFile(r.name,r.text)}catch(e){if(!e.handled)toast(e.message,1)}}})),
      mout),
    speedBox(tsel),
    h('div',{class:'lbl',text:'\u00a0'}),
    out);
  run();
}


const tf=(k,...a)=>a.reduce((z,v)=>z.replace('%s',v),t(k));
function saveFile(name,text,type){const url=URL.createObjectURL(new Blob([text],{type:type||'text/plain'})),a=h('a',{href:url,download:name});document.body.append(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(url),4000)}
/* Password re-auth modal (reveal key, export config, apply backup...) */
function pwAsk(title,hint,btn,run){
  const pw=h('input',{type:'password'}),err=h('div',{class:'err'});
  const go=async()=>{try{await run(pw.value);pw.value=''}catch(e){if(!e.handled)err.textContent=e.message}};
  pw.addEventListener('keydown',e=>{if(e.key==='Enter')go()});
  openModal([h('h3',{text:title}),hint&&h('div',{class:'hint',text:hint}),h('label',{class:'f'},h('span',{text:t('pw_confirm')}),pw),err,h('div',{class:'row'},h('button',{class:'btn pri',onclick:go,text:btn}),h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);pw.focus();
}
/* Speed-test widget (Tunnels/Diagnose) */
function speedBox(tsel){
  const url=h('input',{class:'mono',autocomplete:'off',spellcheck:'false',autocapitalize:'off'});
  const streams=h('select',{},[1,2,4,8].map(n=>h('option',{value:String(n),text:String(n)})));streams.value='4';
  const trend=h('div',{class:'chartwrap'}),hist=h('div',{class:'sphist'}),msg=h('div',{class:'hint'});
  const run=h('button',{class:'btn pri',text:t('sp_run')}),clr=h('button',{class:'btn',text:t('sp_clear'),onclick:async()=>{try{await api('POST','/api/speedtest/clear',{name:tsel.value||'main'});await load()}catch(e){if(!e.handled)msg.textContent=e.message}}});
  const show=list=>{
    const ok=list.filter(x=>x.success);
    trend.replaceChildren(ok.length>1?miniChart(ok.map(x=>x.mbps),{fmt:v=>v.toFixed(1)+' Mbps'}):h('div',{class:'hint',text:t('sp_notrend')}));
    hist.replaceChildren(...(list.length?list.slice(-8).reverse().map(r=>h('div',{class:'sprow'},
      h('span',{class:'lbl',text:new Date(r.ts*1000).toLocaleString()}),
      h('b',{text:r.success?r.mbps.toFixed(1)+' Mbps':'—'}),
      h('span',{class:'lbl',text:r.ttfb_ms!=null?t('sp_ttfb')+' '+Math.round(r.ttfb_ms)+' ms':''}),
      h('span',{class:'pill sm '+(r.success?'ok':'bad'),title:r.error||'',text:(r.ok_streams||0)+'/'+r.streams+' '+(r.success?t('sp_ok'):t('sp_fail'))})
    )):[h('div',{class:'hint',text:t('sp_none')})]));
  };
  const load=async()=>{try{const r=await api('GET','/api/speedtest?name='+encodeURIComponent(tsel.value||'main'));url.placeholder=r.default_url;show(r.results||[])}catch(e){if(!e.handled)msg.textContent=e.message}};
  run.addEventListener('click',async()=>{
    run.disabled=true;run.textContent=t('sp_running');msg.textContent='';
    try{const r=await api('POST','/api/speedtest',{name:tsel.value||'main',url:url.value.trim(),streams:+streams.value,seconds:8});if(!r.success)msg.textContent=r.error||t('sp_fail');await load()}
    catch(e){if(!e.handled)msg.textContent=e.message}
    finally{run.disabled=false;run.textContent=t('sp_run')}
  });
  tsel.addEventListener('change',load);load();
  return h('div',{class:'card'},h('b',{text:t('sp_title')}),h('div',{class:'hint',text:t('sp_hint')}),
    h('div',{class:'two'},h('label',{class:'f'},h('span',{text:t('sp_url')}),url),h('label',{class:'f'},h('span',{text:t('sp_streams')}),streams)),
    h('div',{class:'row'},run,clr),msg,trend,h('div',{class:'lbl',text:t('sp_hist')}),hist);
}
/* MTU "apply & verify" flow */
async function mtuVerify(nm,mtu,out){
  const steps={start:'mv_before',before:'mv_before',apply:'mv_apply_s',after:'mv_after',revert:'mv_revert'};
  let jid;try{jid=(await api('POST','/api/mtu/apply',{name:nm,mtu})).job}catch(e){if(!e.handled)out.textContent=e.message;return}
  const mb=j=>j&&j.mbps!=null?j.mbps.toFixed(1):'?';
  const tick=async()=>{
    if(!out.isConnected)return;
    let j;try{j=await api('GET','/api/mtu/job?id='+jid)}catch(e){if(!e.handled)out.textContent=e.message;return}
    if(j.step==='error'){out.textContent=tf('mv_err',j.error||'?');return}
    if(j.step==='done'){out.textContent=j.decision==='kept'?tf('mv_kept',j.mtu,mb(j.before),mb(j.after)):tf('mv_reverted',j.mtu,mb(j.before),mb(j.after));return}
    out.textContent=t(steps[j.step]||'mv_before');setTimeout(tick,2000);
  };
  out.textContent=t('mv_before');tick();
}
/* ════ SETUP WIZARD modal (pair the second side from a setup link) ════ */
function wizardModal(prefill){if(typeof prefill!=='string')prefill='';
  const link=h('input',{class:'mono',placeholder:'shadowsplit://…',autocapitalize:'off',autocomplete:'off',spellcheck:'false'});if(prefill)link.value=prefill;
  const out=h('div'),err=h('div',{class:'err'}),sev={ok:'✓',warn:'!',fail:'✕'};
  const ifsel=h('select',{}),ifrow=h('label',{class:'f'},h('span',{text:t('f_iface')}),ifsel);ifrow.hidden=true;
  const go=h('button',{class:'btn pri',disabled:true,text:t('wz_create')});
  const edit=h('button',{class:'btn',disabled:true,text:t('wz_edit'),onclick:()=>{if(last){const f=Object.assign({},last.fields,{name:last.name});closeModal();formModal('create',null,f)}}});
  let last=null,timer=null;
  const body=()=>({link:link.value.trim(),interface:ifrow.hidden?'':ifsel.value});
  const check=async()=>{
    err.textContent='';go.disabled=edit.disabled=true;last=null;
    if(!link.value.trim())return;
    try{
      const r=await api('POST','/api/wizard/check',body());
      last=r;go.disabled=!r.ready;edit.disabled=!!r.pair_only;edit.hidden=!!r.pair_only;
      go.textContent=r.pair_only?t('wz_pair'):(r.sync?t('wz_create_pair'):t('wz_create'));
      if(!r.pair_only&&(!(r.ifaces||[]).includes(r.fields.interface)||!ifrow.hidden)){const first=ifrow.hidden,cur=ifsel.value;ifsel.replaceChildren(...(r.ifaces||[]).map(i=>h('option',{value:i,text:i})));if(cur)ifsel.value=cur;ifrow.hidden=false;
        if(first&&ifsel.value)return check()}           // re-check with the interface now shown
      out.replaceChildren(h('div',{class:'row'},h('span',{class:'lbl',text:t('wz_name')}),h('b',{class:'mono',text:r.name})),
        ...r.checks.map(c=>h('div',{class:'chk'},h('div',{class:'i '+c.level,text:sev[c.level]||'i'}),h('div',{class:'ctext'},h('div',{text:chkText(c).title}),chkText(c).hint&&h('div',{class:'hint fix',text:'→ '+chkText(c).hint})))));
    }catch(e){if(!e.handled){err.textContent=e.message;out.replaceChildren()}}
  };
  link.addEventListener('input',()=>{last=null;go.disabled=edit.disabled=true;clearTimeout(timer);timer=setTimeout(check,350)});
  ifsel.addEventListener('change',check);
  go.addEventListener('click',async()=>{
    if(!last)return;go.disabled=true;go.textContent=t('working');
    try{
      const r=await api('POST','/api/wizard/apply',body());closeModal();
      if(r.pair_error)toast(t('wz_pair_fail')+': '+r.pair_error,1);
      else toast(r.created?(r.paired?t('wz_done_both'):t('created')):t('wz_done_pair'));
      S.ov=await api('GET','/api/overview');S.tun=r.name;showView();
      if(r.created&&S.meta.role==='client')testModal({name:r.name,role:'client'},true);
    }catch(e){if(!e.handled){err.textContent=e.message;go.disabled=false;go.textContent=t('wz_create')}}
  });
  openModal([h('h3',{text:t('wz_title')}),h('div',{class:'hint',text:t('wz_hint')}),
    h('label',{class:'f'},h('span',{text:t('paste_link')}),link),ifrow,out,err,
    h('div',{class:'row'},go,edit,h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
  link.focus();if(prefill)check();
}
/* Config export/import (Settings > General) */
function exportImportCard(){
  const file=h('input',{type:'file',accept:'application/json,.json'});file.hidden=true;
  const exp=h('button',{class:'btn',text:t('ex_export'),onclick:()=>pwAsk(t('ex_title'),t('bk_hint'),t('ex_export'),async pw=>{
    const r=await api('POST','/api/config/export',{password:pw});
    saveFile('shadow-config-'+new Date().toISOString().slice(0,10)+'.json',JSON.stringify(r.bundle,null,2),'application/json');closeModal();toast(t('saved'))})});
  const imp=h('button',{class:'btn',text:t('ex_import'),onclick:()=>file.click()});
  file.addEventListener('change',async()=>{
    const f=file.files[0];file.value='';if(!f)return;
    let bundle;try{bundle=JSON.parse(await f.text())}catch(e){toast('JSON?',1);return}
    let r;try{r=await api('POST','/api/config/preview',{bundle})}catch(e){if(!e.handled)toast(e.message,1);return}
    const picks={};
    const rows=r.items.map(it=>{
      const can=it.status==='new'||it.status==='changed';
      const cb=h('input',{type:'checkbox'});cb.checked=can;cb.disabled=!can;picks[it.name]=cb;
      return h('div',{class:'exrow'},h('label',{class:'row'},cb,h('b',{text:it.name}),h('span',{class:'pill sm '+(it.status==='invalid'?'bad':can?'warn':'ok'),text:t('ex_'+it.status)})),
        ...(it.diff||[]).map(d=>h('div',{class:'hint mono',text:d.field+': '+(d.old==null?'—':d.old)+' → '+(d.new==null?'—':d.new)})),
        ...Object.entries(it.errors||{}).map(([k,v])=>h('div',{class:'err',text:k+': '+v})));
    });
    const go=()=>{
      const names=Object.keys(picks).filter(n=>picks[n].checked);
      if(!names.length){toast(t('ex_none'),1);return}
      pwAsk(t('ex_prev'),t('bk_hint'),t('ex_apply'),async pw=>{
        const a=await api('POST','/api/config/apply',{bundle,names,password:pw});
        closeModal();toast(tf('ex_done',a.results.filter(x=>x.ok).length,a.results.length),a.results.some(x=>!x.ok));
        S.ov=await api('GET','/api/overview');showView()});
    };
    openModal([h('h3',{text:t('ex_prev')}),...rows,h('div',{class:'row'},h('button',{class:'btn pri',onclick:go,text:t('ex_apply')}),h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
  });
  return h('div',{class:'card'},h('b',{text:t('ex_title')}),h('div',{class:'hint',text:t('ex_hint')}),h('div',{class:'row'},exp,imp,file));
}


/* ---------- tunnel label / colour / note ---------- */
/* Tunnel label / colour / note */
const TM_COLORS=['blue','green','amber','red','purple','pink','teal'];
function tmChip(x){const m=x.tmeta||{};return m.label?h('span',{class:'tag mc mc-'+(m.color||'none'),text:m.label}):null}
/* Label/colour/note edit modal */
function metaModal(x){
  const m=x.tmeta||{};let color=m.color||'';
  const label=h('input',{value:m.label||'',maxlength:'40',autocomplete:'off'});
  const note=h('textarea',{rows:'3',maxlength:'500'});note.value=m.note||'';
  const err=h('div',{class:'err'});
  const sw=h('div',{class:'swatches'});
  const draw=()=>sw.replaceChildren(...[''].concat(TM_COLORS).map(c=>h('button',{type:'button',class:'swb mc-'+(c||'none')+(color===c?' on':''),title:t(c?'tm_c_'+c:'tm_none'),'aria-label':t(c?'tm_c_'+c:'tm_none'),onclick:()=>{color=c;draw()}})));
  draw();
  const save=async()=>{try{const r=await api('POST','/api/tmeta',{name:x.name,label:label.value,color,note:note.value});
      closeModal();toast(r.peer?(r.peer.ok?t('tm_synced'):t('tm_local')):t('saved'),r.peer&&!r.peer.ok);
      S.ov=await api('GET','/api/overview');showView()}catch(e){if(!e.handled)err.textContent=e.message}};
  openModal([h('h3',{text:t('tm_title')+': '+x.name}),h('div',{class:'hint',text:t('tm_hint')}),
    h('label',{class:'f'},h('span',{text:t('tm_label')}),label),h('div',{class:'f'},h('span',{text:t('tm_color')}),sw),
    h('label',{class:'f'},h('span',{text:t('tm_note')}),note),err,
    h('div',{class:'row'},h('button',{class:'btn pri',onclick:save,text:t('save')}),h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
  label.focus();
}
/* ---------- events: filters and CSV ---------- */
/* Events CSV export */
function evCsv(rows){
  const q=v=>'"'+String(v==null?'':v).replace(/"/g,'""')+'"';
  return '﻿'+['time,level,tunnel,message'].concat(rows.map(e=>[new Date(e.ts*1000).toISOString(),e.level,e.inst,e.msg].map(q).join(','))).join('\r\n')+'\r\n';
}
/* ---------- quick actions (Ctrl/Cmd+K) and shortcuts ---------- */
const NAV_KEYS={o:'overview',t:'tunnels',b:'bridges',h:'history',e:'events',l:'logs',a:'health',d:'diagnose',s:'settings'};
function appReady(){return !!document.querySelector('aside.side,nav.dock')}
function gotoView(v){closeModal();S.view=v;renderShell()}
/* Command-palette entries (go to page, switch theme/language, sign out...) */
function paletteItems(){
  const it=[];
  for(const [k,v] of Object.entries(NAV_KEYS))it.push({k:t('pal_go')+' '+navLabel(v),hint:'g '+k,run:()=>gotoView(v)});
  for(const x of ((S.ov&&S.ov.tunnels)||[]))it.push({k:t('pal_tunnel')+' '+x.name+((x.tmeta&&x.tmeta.label)?' · '+x.tmeta.label:''),run:()=>{S.tun=x.name;gotoView('tunnels')}});
  it.push({k:t('pal_speed'),run:()=>gotoView('diagnose')},
    {k:t('pal_wizard'),run:()=>{closeModal();S.view='tunnels';renderShell();wizardModal()}},
    {k:t('pal_diag'),run:async()=>{closeModal();try{const r=await api('GET','/api/diagnostics');saveFile(r.name,r.text)}catch(e){if(!e.handled)toast(e.message,1)}}},
    {k:t('pal_theme'),run:()=>{closeModal();toggleTheme()}},
    {k:t('pal_lang'),run:()=>{closeModal();S.lang=S.lang==='fa'?'en':'fa';localStorage.setItem('lang',S.lang);renderShell()}},
    {k:t('pal_keys'),hint:'?',run:()=>shortcutsModal()},
    {k:t('pal_logout'),run:()=>{closeModal();doLogout()}});
  return it;
}
/* Command palette UI (Ctrl/Cmd+K) */
function paletteModal(){
  const inp=h('input',{placeholder:t('pal_ph'),autocomplete:'off',spellcheck:'false','aria-label':t('pal_title')}),list=h('div',{class:'pal-list',role:'listbox'});
  let items=paletteItems(),sel=0,shown=[];
  const draw=()=>{
    const q=inp.value.trim().toLowerCase();
    shown=items.filter(i=>!q||i.k.toLowerCase().includes(q)).slice(0,12);if(sel>=shown.length)sel=0;
    list.replaceChildren(...(shown.length?shown.map((i,n)=>h('button',{type:'button',class:'pal-it'+(n===sel?' on':''),role:'option',onclick:()=>i.run(),onmousemove:()=>{if(sel!==n){sel=n;draw()}}},h('span',{text:i.k}),i.hint&&h('kbd',{text:i.hint}))):[h('div',{class:'hint',text:t('pal_none')})]));
  };
  inp.addEventListener('input',()=>{sel=0;draw()});
  inp.addEventListener('keydown',e=>{
    if(e.key==='ArrowDown'){sel=Math.min(sel+1,shown.length-1);draw();e.preventDefault()}
    else if(e.key==='ArrowUp'){sel=Math.max(sel-1,0);draw();e.preventDefault()}
    else if(e.key==='Enter'){if(shown[sel])shown[sel].run();e.preventDefault()}
  });
  openModal([h('h3',{text:t('pal_title')}),inp,list,h('div',{class:'hint',text:t('pal_hint')})]);
  document.querySelector('#ovl .modal').classList.add('pal');draw();inp.focus();
}
/* Keyboard-shortcuts help modal (? key) */
function shortcutsModal(){
  const row=(keys,txt)=>h('div',{class:'kbrow'},h('span',{text:txt}),h('span',{class:'kbk'},...keys.map(k=>h('kbd',{text:k}))));
  const mod=/Mac|iPhone|iPad/.test(navigator.platform)?'⌘':'Ctrl';
  openModal([h('h3',{text:t('kb_title')}),row([mod,'K'],t('kb_palette')),row(['?'],t('kb_help')),row(['Esc'],t('kb_close')),
    h('div',{class:'hint',text:t('kb_goto')}),...Object.entries(NAV_KEYS).map(([k,v])=>row(['g',k],t('kb_'+k))),
    h('div',{class:'row'},h('button',{class:'btn',onclick:closeModal,text:t('close')}))]);
}
let GPEND=0;
document.addEventListener('keydown',e=>{
  if(!appReady())return;
  const tag=(e.target&&e.target.tagName)||'',typing=/^(INPUT|TEXTAREA|SELECT)$/.test(tag)||(e.target&&e.target.isContentEditable);
  if((e.ctrlKey||e.metaKey)&&e.key.toLowerCase()==='k'){e.preventDefault();if(document.querySelector('#ovl .modal.pal'))closeModal();else paletteModal();return}
  if(e.key==='Escape'){if(S.modal)closeModal();return}
  if(typing||e.ctrlKey||e.metaKey||e.altKey||S.modal)return;
  if(e.key==='?'){e.preventDefault();shortcutsModal();return}
  if(GPEND&&Date.now()-GPEND<1500){GPEND=0;const v=NAV_KEYS[e.key.toLowerCase()];if(v){e.preventDefault();gotoView(v)}return}
  if(e.key==='g')GPEND=Date.now();
});
(function(){            // PWA: manifest + a no-cache service worker (installable; API calls are never cached)
  const b=location.pathname.endsWith('/')?location.pathname:location.pathname+'/';
  document.head.append(h('link',{rel:'manifest',href:b+'manifest.webmanifest'}),h('link',{rel:'apple-touch-icon',href:b+'icon.svg'}));
  if('serviceWorker' in navigator&&window.isSecureContext)navigator.serviceWorker.register(b+'sw.js',{scope:b}).catch(()=>{});
})();

/* ---------- settings ---------- */
function localBackupCard(){
  const card=h('div',{class:'card'});
  const draw=r=>{
    const sw=h('input',{type:'checkbox',checked:!!r.local});
    const keep=h('input',{type:'number',min:'1',max:'50',value:String(r.keep),inputmode:'numeric'});
    const save=async body=>{try{draw(await api('POST','/api/settings/backup',body));toast(t('saved'))}catch(e){if(!e.handled)toast(e.message,1)}};
    sw.addEventListener('change',()=>save({local:sw.checked}));
    const files=r.files||[];
    const pr=h('button',{class:'btn dng',text:t('bk_prune'),onclick:async()=>{if(!confirm(t('bk_prune_ask')))return;try{const x=await api('POST','/api/settings/backup/prune',{});draw(x);toast(x.ok?t('saved'):(x.output||t('ps_failed')),!x.ok)}catch(e){if(!e.handled)toast(e.message,1)}}});
    fill(card,h('b',{text:t('bk_local')}),h('div',{class:'hint',text:t('bk_local_hint')}),
      h('label',{class:'rem'},sw,h('span',{text:t('bk_local_on')})),
      r.local&&h('div',{class:'row'},h('label',{class:'f'},h('span',{text:t('bk_keep')}),keep),h('button',{class:'btn',text:t('apply'),onclick:()=>save({keep:+keep.value})})),
      h('div',{class:'kvr'},h('span',{class:'lbl',text:t('bk_files')+' · '+r.dir}),h('b',{dir:'ltr',text:files.length+' · '+fmtB(r.total||0)})),
      files.length>(r.local?r.keep:0)&&h('div',{class:'hint fix',text:t('bk_extra')}),
      files.length?h('div',{class:'row'},pr):null);
  };
  api('GET','/api/settings/backup').then(draw).catch(()=>{});
  return card;
}
function uiCard(){
  const sel=(key,label,opts,num)=>{const i=h('select',{},opts.map(o=>h('option',{value:o[0],text:o[1]})));
    i.value=String(UI[key]);if(![...i.options].some(o=>o.value===i.value))i.value=opts[0][0];
    i.addEventListener('change',()=>{UI[key]=num?+i.value:i.value;saveUI();applyUI();if(key==='theme'||key==='pal'){S.noEnter=1;S.tabSw=1;renderShell()}});   // rebuild so JS-built parts (sidebar label, charts) follow
    return h('label',{class:'f'},h('span',{text:label}),i)};
  const rng=(key,label,min,max,step,unit)=>{const i=h('input',{type:'range',min:String(min),max:String(max),step:String(step),value:String(UI[key])});
    const v=h('span',{class:'val',text:UI[key]+unit});
    const fillTo=()=>i.style.setProperty('--p',((+i.value-min)/(max-min)*100).toFixed(1)+'%');fillTo();
    i.addEventListener('input',()=>{UI[key]=+i.value;v.textContent=i.value+unit;fillTo();saveUI();applyUI()});
    return h('label',{class:'f'},h('span',{},label,v),i)};
  const chk=(key,label)=>{const i=h('input',{type:'checkbox',checked:!!UI[key]});
    i.addEventListener('change',()=>{UI[key]=i.checked;saveUI();applyUI()});
    return h('label',{class:'rem'},i,h('span',{text:label}))};
  const body=h('div',{class:'uibody'},
    h('div',{class:'hint',text:t('ui_hint')}),
    h('div',{class:'uigrid'},
      sel('theme',t('ui_theme'),[['dark',t('th_dark')],['light',t('th_light')],['auto',t('th_auto')]]),
      sel('pal',t('ui_pal'),[['default',t('pal_default')],['pink',t('pal_pink')],['ocean',t('pal_ocean')],['emerald',t('pal_emerald')],['sunset',t('pal_sunset')],['mono',t('pal_mono')]]),
      rng('blur',t('ui_blur'),0,60,2,'px'),
      rng('cblur',t('ui_cblur'),0,80,2,'px'),
      rng('glass',t('ui_glass'),40,140,5,'%'),
      rng('bg',t('ui_bg'),0,150,5,'%'),
      rng('radius',t('ui_radius'),6,28,1,'px'),
      rng('shineAmt',t('ui_shine_amt'),0,150,5,'%'),
      sel('speed',t('ui_speed'),[['1.6',t('sp_slow')],['1',t('sp_norm')],['0.6',t('sp_fast')]],true)),
    h('div',{class:'uichecks'},chk('anim',t('ui_anim')),chk('grid',t('ui_grid')),chk('compact',t('ui_compact')),chk('shine',t('ui_shine'))),
    h('div',{class:'row'},h('button',{class:'btn',text:t('ui_reset'),onclick:()=>{UI=Object.assign({},UI_DEF);saveUI();applyUI();renderShell()}})));
  const head=h('div',{class:'uihead'},h('b',{text:t('ui_title')}));
  return h('div',{class:'card'},head,body);
}
/* ════════════════════════ SETTINGS PAGE (7 sub-tabs below) ════════════════════════ */
async function viewSettings(m){
  let st=S.tabSw&&S.stCache;
  if(!st){m.replaceChildren(skelSettings());st=await api('GET','/api/settings').catch(()=>({watchdog:'off'}));S.stCache=st}
  S.tabSw=0;
  S.setTab=S.setTab||'general';
  const b=(S.meta.build||{});

  // ---- top bar: sign out / restart panel / restart core ----
  const doRestartPanel=async()=>{if(!confirm(t('restart_panel_warn')))return;try{await api('POST','/api/settings/panel/restart',{});toast(t('upd_reconnect'))}catch(e){if(!e.handled)toast(e.message,1)}};
  const doRestartCore=async()=>{if(!confirm(t('restart_core_warn')))return;try{const r=await api('POST','/api/core/restart',{});toast(r.ok?t('restart_core_ok'):t('restart_core_part'));S.ov=await api('GET','/api/overview').catch(()=>S.ov)}catch(e){if(!e.handled)toast(e.message,1)}};
  const topbar=h('div',{class:'row settop'},
    h('button',{class:'btn',onclick:doRestartPanel,text:t('restart_panel')}),
    h('button',{class:'btn',onclick:doRestartCore,text:t('restart_core')}),
    h('div',{class:'sp'}));

  // ---- sub-tabs ----
  const TABS=[['general',t('tab_general')],['appearance',t('tab_appearance')],['panel',t('tab_panel')],['peer',t('tab_peer')],['telegram',t('tab_telegram')],['security',t('tab_security')],['update',t('tab_update')]];
  const TAB_ICO={general:'settings',appearance:'brush',panel:'panel',peer:'net',telegram:'send',security:'shield',update:'download'};
  const tabbar=h('nav',{class:'stabs'},TABS.map(([k,l])=>h('button',{class:S.setTab===k?'on':'',onclick:()=>{S.setTab=k;S.noEnter=1;S.tabSw=1;showView()}},ico(TAB_ICO[k]||'settings'),h('span',{text:l}))));
  const secPick=h('select',{class:'sec-pick','aria-label':t('settings')},TABS.map(([k,l])=>h('option',{value:k,text:l})));
  secPick.value=S.setTab;
  secPick.addEventListener('change',()=>{S.setTab=secPick.value;S.noEnter=1;S.tabSw=1;showView()});

  const sections=[];

  /* Settings > General tab (periodic restart, backup, export/import) */
  if(S.setTab==='general'){
    const wd=h('select',{},['off','30m','1h','6h','12h','24h'].map(v=>h('option',{value:v,text:v})));wd.value=st.watchdog;
    const wdBtn=h('button',{class:'btn',text:t('apply'),onclick:async()=>{try{await api('POST','/api/settings/watchdog',{value:wd.value});st.watchdog=wd.value;if(S.stCache)S.stCache.watchdog=wd.value;toast(t('saved'))}catch(e){if(!e.handled)toast(e.message,1)}}});
    const bkBtn=h('button',{class:'btn',text:t('bk_dl'),onclick:()=>{
      const pw=h('input',{type:'password'}),err=h('div',{class:'err'});
      const go=async()=>{try{const r=await api('POST','/api/backup/download',{password:pw.value});pw.value='';
          const bin=atob(r.b64),u8=new Uint8Array(bin.length);for(let i=0;i<bin.length;i++)u8[i]=bin.charCodeAt(i);
          const url=URL.createObjectURL(new Blob([u8],{type:'application/gzip'})),a=h('a',{href:url,download:r.name});document.body.append(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(url),4000);closeModal();toast(t('saved'))}
        catch(e){if(!e.handled)err.textContent=e.message}};
      pw.addEventListener('keydown',e=>{if(e.key==='Enter')go()});
      openModal([h('h3',{text:t('bk_title')}),h('div',{class:'hint',text:t('bk_hint')}),h('label',{class:'f'},h('span',{text:t('pw_confirm')}),pw),err,h('div',{class:'row'},h('button',{class:'btn pri',onclick:go,text:t('bk_dl')}),h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);pw.focus()}});
    sections.push(
      h('div',{class:'card'},h('b',{text:t('wd')}),h('div',{class:'hint',text:t('wd_hint')}),h('div',{class:'row'},wd,wdBtn)),
      h('div',{class:'card'},h('b',{text:t('bk_title')}),h('div',{class:'hint',text:t('bk_hint')}),h('div',{class:'row'},bkBtn)),
      localBackupCard(),
      exportImportCard(),
      h('div',{class:'card'},h('div',{class:'kv'},
        h('div',{},h('span',{class:'lbl',text:t('role')}),h('span',{class:'v',text:S.meta.role})),
        h('div',{},h('span',{class:'lbl',text:t('panel_ver')}),h('span',{class:'v mono',text:(b.running_panel_version||'?')+' · '+(b.ui_build||'')})),
        h('div',{},h('span',{class:'lbl',text:t('build')}),h('span',{class:'v mono',text:(b.commit||'?').slice(0,12)})),
        h('div',{},h('span',{class:'lbl',text:'Panel'}),h('span',{class:'v',text:`${st.bind||'?'}:${st.port||'?'} ${st.tls?'TLS':'HTTP'}${st.path?'/'+st.path:''}`})))));
  }

  /* Settings > Appearance tab (uses uiCard() above) */
  if(S.setTab==='appearance'){
    sections.push(uiCard());
  }

  /* Settings > Web Panel tab (bind/port/path/TLS) */
  if(S.setTab==='panel'){
    const pbind=h('input',{value:st.bind||'127.0.0.1'});
    const pport=h('input',{value:st.port||7788,inputmode:'numeric'});
    const ppath=h('input',{value:st.path||'',placeholder:t('panel_path_ph')});
    const ptls=h('select',{},[['off','HTTP'],['on','HTTPS (TLS)']].map(a=>h('option',{value:a[0],text:a[1]})));ptls.value=st.tls?'on':'off';
    const psave=h('button',{class:'btn pri',text:t('panel_save'),onclick:async()=>{if(!confirm(t('panel_warn')))return;try{const r=await api('POST','/api/settings/panel',{bind:pbind.value.trim(),port:+pport.value,tls:ptls.value==='on',path:ppath.value.trim()});toast(r.note||t('saved'))}catch(e){if(!e.handled)toast(e.message,1)}}});
    const pdis=h('button',{class:'btn dng',text:t('panel_disable'),onclick:async()=>{if(!confirm(t('panel_dis_warn')))return;try{await api('POST','/api/settings/panel/toggle',{on:false});toast(t('panel_disabled'))}catch(e){if(!e.handled)toast(e.message,1)}}});
    const certp=h('input',{placeholder:t('cert_path_ph')});
    const keyp=h('input',{placeholder:t('key_path_ph')});
    const certerr=h('div',{class:'err'});
    const certsave=h('button',{class:'btn pri',text:t('cert_apply'),onclick:async()=>{
      certerr.textContent='';
      if(!certp.value.trim()||!keyp.value.trim()){certerr.textContent=t('cert_both_required');return}
      if(!confirm(t('panel_warn')))return;
      try{const r=await api('POST','/api/settings/panel',{cert_path:certp.value.trim(),key_path:keyp.value.trim()});toast(r.note||t('saved'));certp.value=keyp.value=''}
      catch(e){if(!e.handled) certerr.textContent=e.message}}});
    sections.push(
      h('div',{class:'card'},h('b',{text:t('panel_cfg')}),h('div',{class:'hint',text:t('panel_cfg_hint')}),
        h('div',{class:'two'},h('label',{class:'f'},h('span',{text:t('panel_bind')}),pbind),h('label',{class:'f'},h('span',{text:t('panel_port')}),pport)),
        h('label',{class:'f'},h('span',{text:t('panel_path')}),ppath,h('div',{class:'hint',text:t('panel_path_hint')})),
        h('label',{class:'f'},h('span',{text:'TLS'}),ptls),
        h('div',{class:'row'},psave,pdis)),
      h('div',{class:'card'},h('b',{text:t('cert_title')}),h('div',{class:'hint',text:t('cert_hint')}),
        h('label',{class:'f'},h('span',{text:t('cert_path')}),certp),
        h('label',{class:'f'},h('span',{text:t('key_path')}),keyp),
        certerr,
        h('div',{class:'row'},certsave)));
  }

  /* Settings > Peer Sync tab */
  if(S.setTab==='peer'){
    const box=h('div',{class:'stack'});
    const T={};                                   // live test results, by panel id
    const ago=ts=>ts?t('ps_ago').replace('%s',fmtD(Date.now()/1000-ts)):t('ps_never');
    const chip=(c,x)=>h('span',{class:'pill sm '+c,text:x});
    const fail=e=>{if(!e.handled)toast(e.message,1)};
    const genPeerTok=()=>{const a=new Uint8Array(32);crypto.getRandomValues(a);return btoa(String.fromCharCode(...a)).replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,'')};
    const tokenModal=(tok,reused)=>openModal([
      h('h3',{text:t('peer_token')}),
      h('div',{class:'hint',text:t(reused?'peer_token_reused':'peer_token_hint')}),
      h('div',{class:'copy mono ltr',text:tok}),
      h('div',{class:'row'},
        h('button',{class:'btn pri',type:'button',text:t('copy'),onclick:()=>copy(tok)}),
        h('button',{class:'btn',type:'button',onclick:closeModal,text:t('close')}))]);
    const state=x=>x==='synced'?chip('ok',t('ps_synced')):x==='conflict'?chip('warn',t('ps_conflict')):x==='queued'?chip('warn',t('ps_queued')):x==='failed'?chip('bad',t('ps_failed')):x==='unpaired'?chip('',t('ps_unp')):null;
    async function draw(){
      let d;try{d=await api('GET','/api/peers')}catch(e){fail(e);return}
      const peerCard=g=>{
        const r=T[g.id],st=g.status||{};
        const pulled=g.status&&g.status.pull_ago!=null&&g.status.pull_ago<45;
        const reach=r?(r.busy?chip('',t('ps_busy')):r.ok?(r.pulled?chip('ok',t('ps_pulled')+' · '+r.pull_ago+' s'):chip('ok',t('ps_reach')+' · '+r.ms+' ms'+(r.route&&r.route!=='direct'?' · '+(r.route.indexOf('tunnel')===0?t('via_tunnel'):t('via_proxy')):''))):(pulled&&!r.auth_failed?chip('ok',t('ps_pulled')):chip('bad',t(r.auth_failed?'ps_token_bad':'ps_unreach')))):
          st.known?(st.ok?chip('ok',t('ps_reach')+(st.route&&st.route!=='direct'?' · '+(st.route.indexOf('tunnel')===0?t('via_tunnel'):t('via_proxy')):'')):(pulled&&!st.auth_failed?chip('ok',t('ps_pulled')):chip('bad',t(st.auth_failed?'ps_token_bad':'ps_unreach')))):chip('',t('ps_unknown'));
        const test=async(names)=>{T[g.id]={busy:1};draw();try{T[g.id]=await api('POST','/api/peers/test',names?{tunnel:names}:{id:g.id})}catch(e){T[g.id]={ok:false,error:e.message,tunnels:{}}}draw()};
        const rows=g.tunnels.map(x=>{
          const has=r&&r.ok&&r.tunnels?r.tunnels[x.name]:null;
          return h('div',{class:'row prow'},
            h('b',{class:'mono',text:x.name}),
            x.config&&(x.config.ok?chip('ok',t('ps_cfg')+' '+t('ps_synced')):x.config.queued?chip('warn',t('ps_cfg')+' '+t('ps_queued')):chip('bad',t('ps_cfg')+' '+t('ps_failed'))),
            x.agent&&state(x.agent.state)&&h('span',{},t('ps_agent')+' ',state(x.agent.state)),
            has===false&&chip('warn',t('ps_remote_missing')+(r.remote_tunnels&&r.remote_tunnels.length?' - '+t('ps_remote_has')+': '+r.remote_tunnels.join(', '):'')),has===true&&chip('ok',t('ps_remote_ok')),
            h('span',{class:'hint',text:t('ps_last')+': '+ago(x.last_sync)}),
            (x.config&&!x.config.ok&&x.config.error)&&h('div',{class:'err',text:x.config.error}),
            (x.agent&&x.agent.error&&x.agent.state!=='synced'&&x.agent.state!=='queued')&&h('div',{class:'err',text:x.agent.error}),
            h('span',{class:'grow'}),
            h('button',{class:'btn sm',text:t('ps_test'),onclick:()=>test(x.name)}),
            h('button',{class:'btn sm dng',text:t('peer_unpair'),onclick:async()=>{if(!confirm(t('ps_confirm_unpair').replace('%s',x.name)))return;try{await api('POST','/api/peers/unpair',{tunnels:[x.name]});toast(t('saved'));draw()}catch(e){fail(e)}}}));
        });
        return h('div',{class:'card'},
          h('div',{class:'row'},h('b',{class:'mono',text:g.peer_url}),reach,h('span',{class:'grow'}),
            h('button',{class:'btn sm',type:'button',text:t('ps_show_tok'),onclick:async()=>{try{const res=await api('POST','/api/peers/token',{id:g.id});if(res&&res.sync_token)tokenModal(res.sync_token,false)}catch(e){fail(e)}}}),
            h('button',{class:'btn sm',text:t('ps_test_all'),onclick:()=>test(null)}),
            h('button',{class:'btn sm dng',text:t('ps_unpair_all'),onclick:async()=>{if(!confirm(t('ps_confirm_all')))return;try{await api('POST','/api/peers/unpair',{id:g.id});toast(t('saved'));draw()}catch(e){fail(e)}}})),
          g.sync_proxy&&h('div',{class:'hint',text:t('sync_proxy')+': '+g.sync_proxy}),
          (g.status&&g.status.note)&&h('div',{class:'hint',text:g.status.note}),
          (r&&!r.ok&&r.error)&&(pulled&&!r.auth_failed?h('div',{class:'hint',text:t('ps_pulled_note')}):h('div',{class:'err',text:r.error})),
          h('div',{class:'stack tight'},rows));
      };
      fill(box,
        h('div',{class:'card'},h('div',{class:'row'},h('b',{text:t('ps_title')}),h('span',{class:'grow'}),h('button',{class:'btn pri',text:t('ps_link_pair'),onclick:()=>wizardModal()}),h('button',{class:'btn',text:t('ps_pair'),onclick:()=>pairDialog(d,[])})),
          h('div',{class:'hint',text:t('ps_hint')}),
          (d.unpaired||[]).length>0&&h('div',{class:'row'},h('span',{class:'hint',text:t('ps_unpaired')+':'}),...d.unpaired.map(n=>h('button',{class:'pill sm',text:n+' +',onclick:()=>pairDialog(d,[n])})))),
        d.peers.length?d.peers.map(peerCard):h('div',{class:'hint',text:t('ps_none')}));
    }
    function pairDialog(d,pre){
      const urls=[...new Set(d.peers.map(g=>g.peer_url))];
      const picks=d.tunnels.map(n=>({n,cb:h('input',{type:'checkbox',checked:pre.includes(n)})}));
      const purl=h('input',{placeholder:'https://<peer-ip>:7788',list:'peerurls'});
      const dl=h('datalist',{id:'peerurls'},urls.map(u=>h('option',{value:u})));
      const ptok=h('input',{class:'grow mono ltr',placeholder:t('peer_token_ph'),autocomplete:'off'});
      const ptokCopy=h('button',{class:'btn sm',type:'button',text:t('copy'),onclick:()=>{if(!ptok.value.trim())ptok.value=genPeerTok();copy(ptok.value.trim())}});
      const ptokGen=h('button',{class:'btn sm',type:'button',text:t('peer_gen_inline'),onclick:()=>{ptok.value=genPeerTok();ptok.focus();ptok.select()}});
      const pproxy=h('input',{placeholder:t('sync_proxy_ph')});
      const plink=h('input',{placeholder:'shadowsplit://…',autocomplete:'off'});
      const reuse=h('div',{class:'hint'}),err=h('div',{class:'err'});
      const known=()=>d.peers.find(g=>g.peer_url.replace(/\/+$/,'').toLowerCase()===purl.value.trim().replace(/\/+$/,'').toLowerCase());
      purl.oninput=()=>{const g=known();reuse.textContent=g?t('ps_reuse'):'';if(g&&!pproxy.value)pproxy.value=g.sync_proxy||''};
      plink.oninput=()=>{try{                        // decoded locally; nothing is sent
        let b=plink.value.trim().replace(/^shadowsplit:\/\//,'').replace(/-/g,'+').replace(/_/g,'/');
        const j=JSON.parse(atob(b+'='.repeat((4-b.length%4)%4)));
        if(j.name){const x=picks.find(p=>p.n===j.name);if(x)x.cb.checked=true}
        if(j.peer_real_ip&&!purl.value){purl.value='https://'+(/:/.test(j.peer_real_ip)?'['+j.peer_real_ip+']':j.peer_real_ip)+':7788';purl.oninput()}
      }catch(e){}};
      const go=async gen=>{err.textContent='';const names=picks.filter(p=>p.cb.checked).map(p=>p.n);
        if(!names.length){err.textContent=t('ps_need_tunnel');return}
        const body={tunnels:names,peer_url:purl.value.trim()};
        if(pproxy.value.trim()||!known())body.sync_proxy=pproxy.value.trim();
        if(gen)body.generate=true;else if(ptok.value.trim())body.sync_token=ptok.value.trim();
        try{
          const r=await api('POST','/api/peers/pair',body);
          closeModal();toast(t('saved'));
          let showTok=r.sync_token||'';
          let reused=!!r.token_reused;
          if(!showTok&&gen){
            try{const tr=await api('POST','/api/peers/token',{tunnels:names});if(tr&&tr.sync_token){showTok=tr.sync_token;reused=true}}catch(_){}
          }
          if(showTok)tokenModal(showTok,reused);
          draw();
        }catch(e){if(!e.handled)err.textContent=e.message}};
      openModal([h('h3',{text:t('ps_pair')}),
        h('div',{class:'f'},h('span',{text:t('ps_pick')}),h('div',{class:'row'},picks.map(p=>h('label',{class:'row'},p.cb,h('span',{class:'mono',text:p.n}))))),
        h('label',{class:'f'},h('span',{text:t('ps_link')}),plink,h('div',{class:'hint',text:t('ps_link_hint')})),
        h('label',{class:'f'},h('span',{text:t('peer_url')}),purl,dl),reuse,
        h('div',{class:'f'},h('span',{text:t('peer_token')}),h('div',{class:'row'},ptok,ptokGen,ptokCopy)),
        h('label',{class:'f'},h('span',{text:t('sync_proxy')}),pproxy,h('div',{class:'hint',text:t('sync_proxy_hint')})),
        err,
        h('div',{class:'row'},h('button',{class:'btn pri',text:t('peer_pair'),onclick:()=>go(false)}),h('button',{class:'btn',title:t('ps_gen_hint'),text:t('peer_gen'),onclick:()=>go(true)}),h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
    }
    sections.push(box);
    await draw();
  }

  /* Settings > Telegram tab */
  if(S.setTab==='telegram'){
    // One form, one Save: everything you change (switches, proxy, token, admins) is kept
    // locally until you press Save, so nothing is lost when the page redraws.
    const box=h('div',{class:'stack'});
    const fail=e=>{if(!e.handled)toast(e.message,1)};
    const fmt=(k,v)=>t(k).replace('%s',v);
    let d=null,F=null,newId='',newName='',newLv='view';
    const load=async()=>{try{d=await api('GET','/api/telegram')}catch(e){fail(e);return false}
      F={enabled:d.enabled,proxy_on:d.proxy_on,proxy:d.proxy||'',token:'',admins:d.admins.map(a=>Object.assign({},a)),alerts:Object.assign({},d.alerts),backup:!!(d.backup&&d.backup.on),dirty:false};newId=newName='';newLv='view';return true};
    const dirty=()=>{F.dirty=true;const n=document.getElementById('tgdirty');if(n)n.textContent=t('tg_unsaved')};
    const pendingAdmin=()=>{const v=newId.trim();if(!v)return null;if(!/^\d+$/.test(v)||+v<=0){throw new Error(t('tg_admin_id'))}
      if(F.admins.some(a=>String(a.id)===v)){throw new Error(t('tg_admin_dup'))}return{id:parseInt(v,10),level:newLv,name:newName.trim()}};
    const save=async()=>{try{const pa=pendingAdmin();if(pa){F.admins.push(pa);newId=newName=''}
        const body={enabled:F.enabled,proxy_on:F.proxy_on,proxy:F.proxy.trim(),admins:F.admins,alerts:F.alerts,backup:F.backup};if(F.token.trim())body.token=F.token.trim();
        await api('POST','/api/telegram',body);toast(t('saved'));await load();render();return true}
      catch(e){if(e.handled)return false;toast(e.message,1);render();return false}};
    function render(){
      const en=h('input',{type:'checkbox',checked:F.enabled});en.addEventListener('change',()=>{F.enabled=en.checked;dirty()});
      const tok=h('input',{type:'password',autocomplete:'off',value:F.token,placeholder:d.has_token?t('tg_token_set'):t('tg_token_ph')});
      tok.addEventListener('input',()=>{F.token=tok.value;dirty()});
      const px=h('input',{value:F.proxy,placeholder:d.proxy_suggest||'host:port',disabled:!F.proxy_on});
      px.addEventListener('input',()=>{F.proxy=px.value;dirty()});
      const pon=h('input',{type:'checkbox',checked:F.proxy_on});
      pon.addEventListener('change',()=>{F.proxy_on=pon.checked;px.disabled=!pon.checked;if(pon.checked&&!F.proxy.trim()&&d.proxy_suggest){F.proxy=px.value=d.proxy_suggest}dirty()});
      const puse=d.proxy_suggest?h('button',{class:'btn sm',type:'button',text:t('tg_proxy_use')+' '+d.proxy_suggest,onclick:()=>{F.proxy_on=true;F.proxy=d.proxy_suggest;dirty();render()}}):null;
      const stt=d.status||{};
      const route=stt.route?h('div',{class:'hint',text:t('tg_route')+': '+stt.route}):null;
      const ls=d.listening||{},age=ls.at?Math.max(0,Math.round(ls.now-ls.at)):null;
      const listen=h('div',{class:'hint'+(ls.expected&&ls.ok===false?' err':''),text:!ls.expected?t('tg_listen_off'):ls.ok===true?fmt('tg_listen_ok',age):ls.ok===false?fmt('tg_listen_bad',ls.error||'?'):t('tg_listen_wait')});
      const stat=h('div',{class:'hint'+(stt.ok===false?' err':''),text:stt.ok===true?fmt('tg_status_ok',stt.bot||'?'):stt.ok===false?fmt('tg_status_bad',stt.error||'?'):t('tg_status_none')});
      const dirtyTxt=h('div',{class:'hint warnt',id:'tgdirty',text:F.dirty?t('tg_unsaved'):''});
      const saveBtn=h('button',{class:'btn pri',text:t('tg_save'),onclick:save});
      const test=h('button',{class:'btn',text:t('tg_test'),onclick:async()=>{
        if(F.dirty&&!await save())return;test.disabled=true;
        try{const r=await api('POST','/api/telegram/test',{});if(r.ok&&!r.listening)toast(t('tg_test_off'),1);else if(r.ok)toast(fmt('tg_test_ok',r.sent));else toast(r.error||(r.errors||[]).join('; ')||t('ps_failed'),1)}catch(e){fail(e)}
        test.disabled=false;await load();render()}});
      const clr=d.has_token&&h('button',{class:'btn dng',text:t('tg_clear_token'),onclick:async()=>{if(!confirm(t('tg_confirm_clear')))return;try{await api('POST','/api/telegram',{token:''});toast(t('saved'));await load();render()}catch(e){fail(e)}}});
      const audit=h('button',{class:'btn',text:t('tg_audit'),onclick:async()=>{try{const r=await api('GET','/api/telegram/audit');
        openModal([h('h3',{text:t('tg_audit')}),r.rows.length?h('div',{class:'aglog'},r.rows.map(e=>h('div',{class:'ev'},h('time',{class:'mono',text:new Date(e.ts*1000).toLocaleString([], {hour12:false})}),h('span',{class:'tag',text:e.action}),h('span',{class:'m',text:[e.name||e.chat,e.target,e.result].filter(Boolean).join(' · ')})))):h('div',{class:'lbl',text:t('tg_audit_empty')}),
          h('div',{class:'row'},h('button',{class:'btn',onclick:closeModal,text:t('close')}))])}catch(e){fail(e)}}});
      const lvSel=(cur,on)=>{const s=h('select',{class:'sm'},d.levels.map(k=>h('option',{value:k,text:t('tg_lv_'+k)})));s.value=cur;s.addEventListener('change',()=>on(s.value));return s};
      const rows=F.admins.map((a,i)=>h('div',{class:'row prow'},h('b',{class:'mono',text:String(a.id)}),h('span',{class:'lbl',text:a.name||''}),h('span',{class:'grow'}),
        lvSel(a.level,v=>{a.level=v;dirty()}),
        h('button',{class:'btn sm dng',text:t('tg_remove'),onclick:()=>{F.admins.splice(i,1);dirty();render()}})));
      const bkOn=h('input',{type:'checkbox',checked:F.backup});bkOn.addEventListener('change',()=>{F.backup=bkOn.checked;dirty()});
      const bkNow=h('button',{class:'btn',text:t('tg_backup_now'),onclick:async()=>{if(F.dirty&&!await save())return;bkNow.disabled=true;try{const r=await api('POST','/api/telegram/backup',{});if(r.ok)toast(fmt('tg_backup_ok',r.sent));else toast(r.error||t('ps_failed'),1)}catch(e){fail(e)}bkNow.disabled=false;await load();render()}});
      const alAll=h('input',{type:'checkbox',checked:F.alerts.on});alAll.addEventListener('change',()=>{F.alerts.on=alAll.checked;dirty();render()});
      const alRows=['down','errors','agent','update','peer'].map(k=>{const c=h('input',{type:'checkbox',checked:F.alerts[k],disabled:!F.alerts.on});c.addEventListener('change',()=>{F.alerts[k]=c.checked;dirty()});
        return h('label',{class:'row prow'},c,h('span',{text:t('tg_al_'+k)}))});
      const trSel=h('select',{class:'sm',disabled:!F.alerts.on},['off','daily','weekly'].map(k=>h('option',{value:k,text:t('tg_tr_'+k)})));trSel.value=F.alerts.traffic;trSel.addEventListener('change',()=>{F.alerts.traffic=trSel.value;dirty()});
      const nid=h('input',{placeholder:t('tg_admin_id'),inputmode:'numeric',value:newId}),nname=h('input',{placeholder:t('tg_admin_name'),value:newName});
      nid.addEventListener('input',()=>{newId=nid.value;if(newId.trim())dirty()});nname.addEventListener('input',()=>{newName=nname.value});
      const nlv=lvSel(newLv,v=>{newLv=v});
      const add=h('button',{class:'btn',text:t('tg_add'),onclick:()=>{try{const pa=pendingAdmin();if(!pa)return;F.admins.push(pa);newId=newName='';dirty();render()}catch(e){toast(e.message,1)}}});
      fill(box,
        h('div',{class:'card'},h('div',{class:'row'},h('b',{text:t('tg_title')}),h('span',{class:'grow'}),h('label',{class:'agsw'},en,h('span',{text:t('tg_enable')}))),
          h('div',{class:'hint',text:t('tg_hint')}),
          h('label',{class:'f'},h('span',{text:t('tg_token')}),tok,h('div',{class:'hint',text:t('tg_token_hint')})),
          h('div',{class:'f'},h('div',{class:'row'},h('span',{text:t('tg_proxy')}),h('span',{class:'grow'}),h('label',{class:'agsw'},pon,h('span',{text:t('tg_proxy_on')}))),px,
            h('div',{class:'hint',text:t('tg_proxy_hint')}),h('div',{class:'hint',text:d.proxy_suggest?t('tg_proxy_fmt').replace('%s',d.proxy_suggest):t('tg_proxy_nosuggest')}),puse&&h('div',{class:'row'},puse))),
        h('div',{class:'card'},h('div',{class:'row'},h('b',{text:t('tg_notif')}),h('span',{class:'grow'}),h('label',{class:'agsw'},alAll,h('span',{text:t('tg_notif_on')}))),
          h('div',{class:'hint',text:t('tg_alerts_hint')}),
          h('div',{class:'stack tight'},alRows),
          h('label',{class:'f'},h('span',{text:t('tg_traffic')}),trSel,h('div',{class:'hint',text:t('tg_traffic_hint')}))),
        h('div',{class:'card'},h('div',{class:'row'},h('b',{text:t('tg_backup')}),h('span',{class:'grow'}),h('label',{class:'agsw'},bkOn,h('span',{text:t('tg_backup_on')}))),
          h('div',{class:'hint',text:t('tg_backup_hint')}),
          h('div',{class:'row'},bkNow,h('span',{class:'lbl',text:(d.backup&&d.backup.last)?t('tg_backup_last')+' '+fmtD(Date.now()/1000-d.backup.last)+' '+t('ago'):t('tg_backup_never')}))),
        h('div',{class:'card'},h('b',{text:t('tg_admins')}),h('div',{class:'hint',text:t('tg_lv_hint')}),
          h('div',{class:'stack tight'},rows),
          h('div',{class:'two'},h('label',{class:'f'},h('span',{text:t('tg_admin_id')}),nid),h('label',{class:'f'},h('span',{text:t('tg_admin_name')}),nname)),
          h('div',{class:'row'},nlv,add)),
        h('div',{class:'card'},dirtyTxt,h('div',{class:'row'},saveBtn,test,clr,audit),stat,listen,route,h('div',{class:'hint',text:t('tg_alerts_hint')})));
    }
    sections.push(box);
    if(await load())render();
  }

  /* Settings > Security tab (password) */
  if(S.setTab==='security'){
    const o=h('input',{type:'password',autocomplete:'current-password'}),n=h('input',{type:'password',autocomplete:'new-password'}),perr=h('div',{class:'err'});
    const pwBtn=h('button',{class:'btn pri',text:t('save'),onclick:async()=>{perr.textContent='';try{await api('POST','/api/settings/password',{old:o.value,new:n.value});o.value=n.value='';toast(t('saved'))}catch(e){if(!e.handled)perr.textContent=e.message}}});
    sections.push(
      h('div',{class:'card'},h('b',{text:t('chg_pw')}),h('label',{class:'f'},h('span',{text:t('old_pw')}),o),h('label',{class:'f'},h('span',{text:t('new_pw')}),n),perr,pwBtn));
  }

  /* Settings > Update tab */
  if(S.setTab==='update'){
    const uver=h('div',{class:'verbox'});
    const ubuild=h('div',{class:'hint',text:t('running')});
    const uprog=h('div',{class:'uprogress hide'});
    const ulog=h('pre',{class:'log ulog'});
    const ubtn=btn({variant:'primary',icon:'download',label:t('upd_now')});
    const ucheck=h('button',{class:'btn',text:t('upd_check')});
    const ucancel=btn({variant:'danger',label:t('upd_cancel')});
    ucancel.hidden=true;
    const uref=async(chk)=>{
      try{
        const r=await api('GET','/api/update/status'+(chk===false?'?check=0':''));
        const stx=r.running?t('upd_running'):r.failed?(t('upd_failed')+' (exit '+(r.exit||'?')+')'):r.error?r.error:r.available?t('upd_avail'):t('upd_latest');
        fill(uver,
          h('div',{class:'vrow'},h('span',{class:'lbl',text:t('panel_ver')}),h('b',{class:'mono',text:r.panel_version||'?'}),h('span',{class:'tag mono',text:'UI '+(r.ui_build||'')})),
          h('div',{class:'vrow'},h('span',{class:'lbl',text:t('core_commit')}),h('span',{class:'v mono',text:(r.current||'?')})),
          r.built&&h('div',{class:'vrow'},h('span',{class:'lbl',text:t('upd_built')}),h('span',{class:'v mono',text:r.built})));
        ubuild.textContent=(r.latest?t('upd_new')+' '+t('core_commit')+': '+r.latest+'  ·  ':'')+stx+(r.route?'  ·  '+t('upd_via')+' '+r.route:'');
        ulog.textContent=r.log||'';ulog.scrollTop=ulog.scrollHeight;
        ubtn.disabled=(!r.available&&!r.failed)||!!r.running;
        ucancel.hidden=!r.running;
        setBtnIcon(ubtn,'download',!!r.running);
        uprog.classList.toggle('hide',!r.running);
        if(r.running){clearInterval(S.timer);S.timer=setInterval(()=>uref(false),3000)} else if(S.timer){clearInterval(S.timer);S.timer=null}
      }catch(e){ubuild.textContent=t('upd_reconnect');clearInterval(S.timer);S.timer=setInterval(()=>uref(false),4000)}
    };
    ubtn.onclick=async()=>{if(!confirm(t('upd_warn')))return;try{await api('POST','/api/update',{});toast(t('upd_started'));uprog.classList.remove('hide');ucancel.hidden=false;setBtnIcon(ubtn,'download',true);ubtn.disabled=true;clearInterval(S.timer);S.timer=setInterval(()=>uref(false),3000);uref(false)}catch(e){if(!e.handled)toast(e.message,1)}};
    ucancel.onclick=async()=>{if(!confirm(t('upd_cancel_ask')))return;ucancel.disabled=true;try{await api('POST','/api/update/cancel',{});toast(t('upd_cancelled'));uref(false)}catch(e){if(!e.handled)toast(e.message,1)}finally{ucancel.disabled=false}};
    ucheck.onclick=()=>uref(true);
    uref(true);
    const uvia=h('input',{type:'checkbox'});
    const uprx=h('input',{class:'mono',placeholder:'user:password@host:port',autocomplete:'off',spellcheck:'false'});
    const utok=h('input',{type:'password',class:'mono',autocomplete:'new-password',spellcheck:'false',placeholder:'ghp_…'});
    const udel=h('button',{class:'btn dng sm',text:t('upd_tok_del'),onclick:async()=>{if(!confirm(t('upd_tok_del_ask')))return;try{await api('POST','/api/settings/update',{github_token:''});toast(t('saved'));utok.placeholder='ghp_…';udel.hidden=true;uref(true)}catch(e){if(!e.handled)toast(e.message,1)}}});
    udel.hidden=true;
    const usave=h('button',{class:'btn',text:t('save')});
    api('GET','/api/settings/update').then(r=>{uvia.checked=!!r.via_tunnel;uprx.value=r.proxy||'';if(r.has_pass)uprx.placeholder='••••••••';if(r.has_token){utok.placeholder='••••••••';udel.hidden=false}}).catch(()=>{});
    usave.onclick=async()=>{try{const body={via_tunnel:uvia.checked,proxy:uprx.value.trim()};if(utok.value.trim())body.github_token=utok.value.trim();await api('POST','/api/settings/update',body);if(utok.value.trim()){utok.value='';utok.placeholder='••••••••';udel.hidden=false}toast(t('saved'));uref(true)}catch(e){if(!e.handled)toast(e.message,1)}};
    sections.push(
      h('div',{class:'card'},h('b',{text:t('upd_title')}),h('div',{class:'hint',text:t('upd_hint')}),uver,ubuild,uprog,h('div',{class:'row'},ubtn,ucheck,ucancel),ulog),
      h('div',{class:'card'},h('b',{text:t('upd_route')}),h('div',{class:'hint',text:t('upd_route_hint')}),
        h('label',{class:'row'},uvia,h('span',{text:t('upd_via_tunnel')})),
        h('label',{class:'f'},h('span',{text:t('upd_proxy')}),uprx),
        h('label',{class:'f'},h('span',{text:t('upd_tok')}),utok),h('div',{class:'hint',text:t('upd_tok_hint')}),
        h('div',{class:'row'},usave,udel)));
  }

  m.replaceChildren(topbar,h('div',{class:'setwrap'},tabbar,secPick,h('div',{class:'stack setbody'+(S.setTab==='telegram'||S.setTab==='peer'?' sep':'')},...sections)));
}

/* ---------- start ---------- */
applyLang();
api('GET','/api/session').then(()=>boot()).catch(e=>{if(!e.handled)renderLogin()});
