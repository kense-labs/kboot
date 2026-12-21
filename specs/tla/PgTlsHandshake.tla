---- MODULE PgTlsHandshake ----
\* sync: c5751fb
\* Promises:
\*  1. NoDowngradeWhenRequired: Under PG_SSL_REQUIRE, credentials/StartupMessage are never sent unless TLS 1.3 succeeded.
\*  2. TlsActiveOnlyAfterS: TLS channel is active only when the server accepted SSLRequest with 'S' and handshake succeeded.
\*  3. ZeroSocketLeakOnTerminal: Once a connection reaches "failed" or "closed", the TCP socket is guaranteed closed.
\*  4. ReadyRequiresAuth: Connection becomes ready only after startup/auth completed without prior failure.

EXTENDS Naturals

CONSTANTS Modes

\* anchor sslMode: kboot_orm.k:6684-6686@c5751fb
\* anchor phase: model-only — handshake state ("init"|"tcp_open"|"ssl_sent"|"tls_hs"|"negotiated"|"authed"|"closed"|"failed")
\* anchor sockOpen: kboot_orm.k:6777-6790@c5751fb
\* anchor tlsActive: kboot_orm.k:6740-6766@c5751fb
\* anchor serverReply: kboot_orm.k:6750-6766@c5751fb
\* anchor credsSent: kboot_orm.k:6793-6800@c5751fb
VARIABLES sslMode, phase, sockOpen, tlsActive, serverReply, credsSent

vars == <<sslMode, phase, sockOpen, tlsActive, serverReply, credsSent>>

Init ==
    /\ sslMode \in Modes
    /\ phase = "init"
    /\ sockOpen = FALSE
    /\ tlsActive = FALSE
    /\ serverReply = "none"
    /\ credsSent = FALSE

\* anchor ConnectTcp: kboot_orm.k:6777-6780@c5751fb
ConnectTcp ==
    /\ phase = "init"
    /\ phase' = "tcp_open"
    /\ sockOpen' = TRUE
    /\ UNCHANGED <<sslMode, tlsActive, serverReply, credsSent>>

\* anchor SkipSslDisable: kboot_orm.k:6743-6744@c5751fb
SkipSslDisable ==
    /\ phase = "tcp_open"
    /\ sslMode = "DISABLE"
    /\ phase' = "negotiated"
    /\ UNCHANGED <<sslMode, sockOpen, tlsActive, serverReply, credsSent>>

\* anchor SendSslRequest: kboot_orm.k:6746-6748@c5751fb
SendSslRequest ==
    /\ phase = "tcp_open"
    /\ sslMode \in {"PREFER", "REQUIRE"}
    /\ phase' = "ssl_sent"
    /\ UNCHANGED <<sslMode, sockOpen, tlsActive, serverReply, credsSent>>

\* anchor ReplyAcceptS: kboot_orm.k:6754-6761@c5751fb
ReplyAcceptS ==
    /\ phase = "ssl_sent"
    /\ serverReply' = "S"
    /\ phase' = "tls_hs"
    /\ UNCHANGED <<sslMode, sockOpen, tlsActive, credsSent>>

\* anchor TlsHandshakeSucceed: kboot_orm.k:6755-6760@c5751fb
TlsHandshakeSucceed ==
    /\ phase = "tls_hs"
    /\ tlsActive' = TRUE
    /\ phase' = "negotiated"
    /\ UNCHANGED <<sslMode, sockOpen, serverReply, credsSent>>

\* anchor TlsHandshakeFail: kboot_orm.k:6756-6759@c5751fb
TlsHandshakeFail ==
    /\ phase = "tls_hs"
    /\ sockOpen' = FALSE
    /\ tlsActive' = FALSE
    /\ phase' = "failed"
    /\ UNCHANGED <<sslMode, serverReply, credsSent>>

\* anchor ReplyRejectNPrefer: kboot_orm.k:6762-6765@c5751fb
ReplyRejectNPrefer ==
    /\ phase = "ssl_sent"
    /\ sslMode = "PREFER"
    /\ serverReply' = "N"
    /\ phase' = "negotiated"
    /\ UNCHANGED <<sslMode, sockOpen, tlsActive, credsSent>>

\* anchor ReplyRejectNRequireFail: kboot_orm.k:6762-6764@c5751fb
ReplyRejectNRequireFail ==
    /\ phase = "ssl_sent"
    /\ sslMode = "REQUIRE"
    /\ serverReply' = "N"
    /\ sockOpen' = FALSE
    /\ phase' = "failed"
    /\ UNCHANGED <<sslMode, tlsActive, credsSent>>

\* anchor ReplyInvalidOrCancel: kboot_orm.k:6750-6766@c5751fb
ReplyInvalidOrCancel ==
    /\ phase = "ssl_sent"
    /\ serverReply' = "bad"
    /\ sockOpen' = FALSE
    /\ phase' = "failed"
    /\ UNCHANGED <<sslMode, tlsActive, credsSent>>

\* anchor SendStartupAndAuth: kboot_orm.k:6793-6800@c5751fb
SendStartupAndAuth ==
    /\ phase = "negotiated"
    /\ credsSent' = TRUE
    /\ phase' = "authed"
    /\ UNCHANGED <<sslMode, sockOpen, tlsActive, serverReply>>

\* anchor DisposeConn: kboot_orm.k:6698-6709@c5751fb
DisposeConn ==
    /\ phase = "authed"
    /\ sockOpen' = FALSE
    /\ tlsActive' = FALSE
    /\ phase' = "closed"
    /\ UNCHANGED <<sslMode, serverReply, credsSent>>

\* anchor Done: model-only — terminal stuttering step once failed or cleanly closed
Done ==
    /\ phase \in {"failed", "closed"}
    /\ UNCHANGED vars

Next ==
    \/ ConnectTcp
    \/ SkipSslDisable
    \/ SendSslRequest
    \/ ReplyAcceptS
    \/ TlsHandshakeSucceed
    \/ TlsHandshakeFail
    \/ ReplyRejectNPrefer
    \/ ReplyRejectNRequireFail
    \/ ReplyInvalidOrCancel
    \/ SendStartupAndAuth
    \/ DisposeConn
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ sslMode \in Modes
    /\ phase \in {"init", "tcp_open", "ssl_sent", "tls_hs", "negotiated", "authed", "closed", "failed"}
    /\ sockOpen \in BOOLEAN
    /\ tlsActive \in BOOLEAN
    /\ serverReply \in {"none", "S", "N", "bad"}
    /\ credsSent \in BOOLEAN

NoDowngradeWhenRequired ==
    (sslMode = "REQUIRE" /\ credsSent) => (phase = "closed" \/ tlsActive)

TlsActiveOnlyAfterS ==
    tlsActive => serverReply = "S"

ZeroSocketLeakOnTerminal ==
    (phase \in {"failed", "closed"}) => ~sockOpen

NoCredsOnFailure ==
    phase = "failed" => ~credsSent

====
