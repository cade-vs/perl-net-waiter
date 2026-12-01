# NAME

Net::Waiter - compact INET socket server

# SYNOPSIS

    package MyWaiter;
    use strict;
    use parent qw( Net::Waiter );

    sub on_accept_ok
    {
      my $self = shift;
      my $sock = shift;
      my $peerhost = $sock->peerhost();
      print "client connected from $peerhost\n";
    }

    sub on_process
    {
      my $self = shift;
      my $sock = shift;
      print $sock "hello world\n";
      return 1; # true keeps preforked kid running, see on_process() below
    }

    #--------------------------------------------------

    package main;
    use strict;
    use MyWaiter;

    my $server = MyWaiter->new( PORT => 9123 );
    my $res = $server->run();
    print "waiter result: $res\n"; # 0 is ok, >0 is error

# DESCRIPTION

Net::Waiter is a base class which implements compact INET network socket server.  

It has two modes: forking (the server process accepts each connection and
forks a process to handle it) and preforking (several processes are forked
in advance and each accepts and handles connections). Forked processes are
managed by Data::Tools::Process::ForkPool and report their busy/idle state
to the server process over socket pairs.

# METHODS/FUNCTIONS

## new( OPTION => VALUE, ... )

Creates new Net::Waiter object and sets its options:

    PORT    => 9123, # which port to listen on
    PREFORK =>    8, # how many preforked processes, 0 or missing for forking server
    MAXFORK =>   32, # max count of forked processes (both modes), defaults to 1024
    NOFORK  =>    0, # if 1 will not fork, see NOFORK below
    TIMEOUT =>    4, # timeout for accepting connections, 1..3600, defaults to 4 seconds
    SSL     =>    1, # use SSL

    PX_IDLE =>   31, # prefork exit idle time in seconds, defaults to 31

    PROP_SIGUSR => 1, # if true, will propagate USR1/USR2 signals to childs
    
    DEBUG   =>    1, # enable debug mode, prints debug messages

if PREFORK is negative, the absolute value will be used for PREFORK count
and for MAXFORK count when MAXFORK is not given (or not positive).

NOFORK is debug mode for forking server (ignored when PREFORK is used):
connections are accepted and processed one by one inside the server process,
no process is forked. The server process stays the server: is\_child() is
false, server signal handlers are kept. Handlers for kids (on\_child\_start(),
on\_process(), on\_child\_exit(), etc.) are called inside the server process.
Error (die) inside them is not caught and leaves run().

if SSL is enabled then additional IO::Socket::SSL options can be added:

    SSL_cert_file   => 'cert.pem',
    SSL_key_file    => 'key.pem', 
    SSL_ca_file     => 'ca.pem',
    SSL_verify_mode => 1,

for further details, check IO::Socket::SSL docs. all SSL\_ options are allowed.

The SSL handshake is not done by accept() but by the process which handles
the connection (forked or preforked process, in NOFORK mode the server
process), after on\_accept\_ok() and on\_child\_start(), before on\_process().
Net::Waiter sets SSL\_startHandshake => 0 and calls accept\_SSL(). Handshake
wait is limited to TIMEOUT seconds, so a slow or silent client does not
block the server or a preforked process.

## run()

This executes server main loop. It will create new server socket, set
options (listen port, ssl options, etc.) then fork and call handlers along
the way.

Signal handlers set by run() (INT, TERM, CHLD, HUP, USR1, USR2) are local to
it, the previous ones are restored when run() returns.

Run returns exit code:

      0 -- ok
    100 -- cannot create server listen socket

## break\_main\_loop()

Breaks main server loop. Calling break\_main\_loop() is possible from parent 
server process handler functions (see EVENT HANDLING FUNCTIONS below) but it will 
not break the main loop immediately. It will just raise flag which will stop 
when control is returned to the next server loop. INT and TERM signals call it.

Inside preforked process it makes the process exit after the current
connection.

## ssl\_in\_use()

Returns true (1) if current setup uses SSL (useful mostly inside handlers).

## is\_child()

Returns true (1) if this process is client/child process (useful mostly inside handlers).
In NOFORK mode always false.

## get\_server\_socket()

Returns server (listening) socket object. Valid in parent only, while run()
is running, otherwise returns undef.

## get\_client\_socket()

Returns client (connected) socket object. Valid in kids after the first
accepted connection and in NOFORK mode server process while the connection is
processed, otherwise returns undef. Not set in forking server process (use
the socket argument of on\_accept\_ok() and on\_maxforked()).

## get\_busy\_kids\_count()

Returns the count of all forked busy processes (which are already accepted connection).
In array context returns two integers: busy process count and all forked processes count.
Only the parent (server) process knows the busy count, in forked processes
it returns undef.

## get\_kids\_count()

Returns the count of all forked processes. Available only in parent process,
in forked processes returns undef. Updated on each main loop tick.

## get\_kid\_pids()

Returns list of forked child pids. Available only in parent processes.

## get\_parent\_pid()

Returns the server (parent) process pid, set by run().

## propagate\_signal( 'SIGNAME' )

Sends signal 'SIGNAME' to all child processes.

## stop\_all\_kids( 'SIGNAME' )

Sends signal 'SIGNAME' (defaults to TERM) to all child processes each second
until all exit, for up to 8 seconds. Called by run() at the end. Available
only in parent process.

## im\_busy() and im\_idle()

Report busy/idle state of the current forked process to the server process.
Called by Net::Waiter around on\_process(). Do nothing in the server process.

## socket\_can\_read( $socket, $timeout ) and socket\_can\_write( $socket, $timeout )

Functions (not methods). Return true if $socket is ready for reading
(writing) within $timeout seconds.

# EVENT HANDLING FUNCTIONS

All of the following methods are empty in the base implementation and are
expected to be reimplemented. The list order below is chronological but the
most important function which must be reimplemented is on\_process().

## on\_server\_begin()

Called by run() at start, after signal handlers setup, before listen socket
is created.

## on\_listen\_ok()

Called when listen socket is ready but no connection is accepted yet.

## on\_accept\_error( $error )

Called if there is an error with accepting connections. Gets error message
as 1st argument. Accept lost to another preforked process or interrupted by
a signal is not reported.

## on\_accept\_ok( $client\_socket )

Called when new connection is accepted without error. In forking mode called
in the server process, in PREFORK mode in the preforked process.

With SSL the SSL handshake is not done yet here (in all modes, see SSL
above), the socket must not be read or written. The same applies to
on\_maxforked().

## on\_fork\_ok( $child\_pid )

Called when new process is forked. This will be executed inside the server
(parent) process and will have forked (child) process pid as 1st argument.

## on\_process( $client\_socket )

Called when socket is ready to be used. This is the place where the actual
work must be done. It must be reimplemented.

In PREFORK mode the return value controls the preforked process: true keeps
it running and accepting next connections, false makes it exit after this
connection. The base implementation returns false. Return value is ignored
in forking mode, where each process handles single connection.

## on\_prefork\_child\_idle

Called on preforked childs, when accept timeouts (see 'TIMEOUT' option).

## on\_forking\_idle

Called on forking mode parent, when accept timeouts (see 'TIMEOUT' option).

## on\_maxforked( $client\_socket )

Called if client socket is accepted but MAXFORK count reached. This can be
used to advise the situation over the socket (not with SSL, see
on\_accept\_ok()) and will be called right before client socket close.

note: this handler is only used for FORKING server. preforked servers will
not accept the socket at all if MAXFORK has been reached. the reason is that
forking server may release child process during the accept() call.

## on\_child\_start()

Called right after fork, in the forked child, after initial setup but just before processing start.
In NOFORK mode called inside the server process for each connection.

## on\_child\_exit()

Called inside a child, just before forked or preforked child exits.
In NOFORK mode called inside the server process after each connection.

## on\_close( $client\_socket )

Called right before client socket will be closed, after on\_process().
In forking server it is also called inside the server process when MAXFORK
has been reached (after on\_maxforked()) and when fork fails.

## on\_server\_close()

Called right before server (listen) socket is closed (i.e. when main loop 
is interrupted). This is the last handler to be called on each run().

## on\_ssl\_error( $ssl\_handshake\_error )

Called when SSL handshake or other error encountered. Gets error message as 1st argument.
Called in the process which handles the connection (forked or preforked
process, in NOFORK mode the server process), also on handshake timeout
("SSL handshake timeout"). on\_process() is not called for such connection,
on\_close() is.

## on\_sig\_child( $child\_pid, $wait\_status )

Called when child/client process finishes. It executes only inside the parent/server
process and gets child pid as 1st argument and its wait status ($?) as 2nd.
It is called from the main loop when the child is reaped, not from the
SIGCHLD signal handler. In forking mode children are reaped on each accepted
connection and at least every TIMEOUT seconds. In PREFORK mode right after
child exits (SIGCHLD interrupts main loop sleep) and at least every 4 seconds.

## on\_sig\_hup()

Called when server process receives HUP signal.

## on\_sig\_usr1()

Called when server process receives USR1 signal.

## on\_sig\_usr2()

Called when server process receives USR2 signal.

## on\_child\_sig\_hup()

Called when forked (child) process receives HUP signal.

## on\_child\_sig\_usr1()

Called when forked (child) process receives USR1 signal.

## on\_child\_sig\_usr2()

Called when forked (child) process receives USR2 signal.

## log() and log\_debug()

Called when Waiter prints (debug) messages. Should be reimplemented to use
specific log facility. By default it prints messages to STDERR. Can be
reimplemented empty to supress any messages.

# NOTES

in PREFORK mode, fixed initial number of processes will be forked. each will
accept socket and wait for connection. when all or almost all are busy, the
server forks PREFORK more, up to MAXFORK. if a process which already handled
connection waits for the next one longer than a limit (default to 31
seconds, see PX\_IDLE option above) the process will exit and main process
will decide if new one should be forked or not. processes which have not
handled any connection yet do not exit on idle.

PREFORK process count may momentarily fall under the initial/lower count limit 
if several processes exit on idle.

the server process notices busy/idle state changes on its next main loop
tick (up to 4 seconds in PREFORK mode).

SIG\_CHLD handler defaults to IGNORE in child processes. 
whoever forks further here, should reinstall signal handler if needed. 

run() sets SIG\_CHLD in the server process: empty handler in PREFORK mode
(only to interrupt main loop sleep), DEFAULT in forking mode. it must not be
changed.

child processes are forked by Data::Tools::Process::ForkPool and placed in
their own process group. they must not change it (setsid(), setpgrp(),
daemonizing). the server (parent) process must not fork or reap on its own
(fork(), wait(), waitpid( -1, ... ), $SIG{ 'CHLD' } = 'IGNORE'), system(),
qx// and piped open() are fine. terminal signals (Ctrl-C) reach only the
parent, which stops the children.

children report busy/idle state over socket pairs, Linux only.

preforked children exit when the server (parent) process is gone (killed,
crashed), checked before each accept wait.

# TODO

    (more docs)

# REQUIRED MODULES

Net::Waiter tries to use as few modules as possible. Currently only those
modules are in use:

    * IO::Socket::INET;
    * Data::Tools::Process::ForkPool 1.61 (Data-Tools-Process)
    * Data::Dumper;
    * IO::Socket::SSL (only if SSL is used)

# DEMO

For demo server check 'demo' directory in the source tar package or at the
GITHUB repository:

    https://github.com/cade-vs/perl-net-waiter/tree/master/demo  

# GITHUB REPOSITORY

    https://github.com/cade-vs/perl-net-waiter

    git@github.com:cade-vs/perl-net-waiter.git

    git clone https://github.com/cade-vs/perl-net-waiter.git
    

# AUTHOR

    Vladi Belperchinov-Shabanski "Cade"

    <cade@noxrun.com> <cade@bis.bg> <cade@cpan.org>

    http://cade.noxrun.com

# LICENSE

GPL v2, see COPYING file for full license text.
