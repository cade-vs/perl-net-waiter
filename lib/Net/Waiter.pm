##############################################################################
#
#  Net::Waiter concise INET socket server
#  (c) Vladi Belperchinov-Shabanski "Cade" 2015-2026
#  http://cade.noxrun.com
#        <cade@noxrun.com> <cade@bis.bg> <cade@cpan.org>
#
#  GPL v2, see COPYING
#
##############################################################################
package Net::Waiter;
use strict;
use IO::Socket::INET;
use Data::Tools::Process::ForkPool 1.61;
use Data::Dumper;

our $VERSION = '1.30';

##############################################################################
            
sub new
{
  my $class = shift;
  $class = ref( $class ) || $class;
  
  my %opt = @_;
  
  my $self = { 
               PORT    => $opt{ 'PORT'    },         # which port to listen on
               PREFORK => $opt{ 'PREFORK' },         # how many preforked processes, 0 means forking server
               MAXFORK => $opt{ 'MAXFORK' } || 1024, # max count of forked processes
               NOFORK  => $opt{ 'NOFORK'  },         # no fork, connections processed in server process (debug)
               TIMEOUT => $opt{ 'TIMEOUT' } || 4,    # timeout for accept(), default 4 seconds

               PX_IDLE => $opt{ 'PX_IDLE' } || 31,   # process exit idle, used in preforked processes
               
               PROP_SIGUSR => $opt{ 'PROP_SIGUSR' },

               DEBUG   => $opt{ 'DEBUG'   }, # debug level, true to enable or positive number for debug level
    
               SSL     => $opt{ 'SSL'     }, # use SSL
               OPT     => \%opt,
             };

  if( $opt{ 'SSL' } )
    {
    $self->{ 'SSL_OPTS' } = {};
    while( my ( $k, $v ) = each %opt )
      {
      next unless $k =~ /^SSL_/;
      $self->{ 'SSL_OPTS' }{ $k } = $v;
      }
    }

  my $pf = $self->{ 'PREFORK' };
  if( $pf < 0 )
    {
    # if PREFORK is negative, it will be absolute prefork and maxfork count,
    # unless positive MAXFORK is given (MAXFORK above is already defaulted)
    $self->{ 'PREFORK' } = abs( $pf );
    $self->{ 'MAXFORK' } = abs( $pf ) unless $opt{ 'MAXFORK' } > 0;
    }

  # timeout cap
  $self->{ 'TIMEOUT' } =    1 if $self->{ 'TIMEOUT' } <    1; # avoid busyloop
  $self->{ 'TIMEOUT' } = 3600 if $self->{ 'TIMEOUT' } > 3600; # 1 hour max should be enough :)

  $self->{ 'PX_IDLE' } = 31 if $self->{ 'PX_IDLE' } < 1;
             
  bless $self, $class;
  return $self;
}

##############################################################################

sub run
{
  my $self = shift;

  $self->{ 'PARENT_PID'      } = $$;
  # own fork pool per server object and process
  $self->{ 'POOL'            } = 'NET_WAITER_' . $$ . '_' . ( 0 + $self );
  # allow run() again after the main loop was broken
  $self->{ 'BREAK_MAIN_LOOP' } = 0;

  if( $self->ssl_in_use() )
    {
    eval { require IO::Socket::SSL; };
    die "SSL not available: $@" if $@;
    }

  # local: caller's signal handlers are restored when run() returns (or dies)
  local $SIG{ 'INT'   } = sub { $self->break_main_loop(); };
  local $SIG{ 'TERM'  } = sub { $self->break_main_loop(); };
  # kids are reaped by the fork pool in the main loop, no waitpid( -1 ) and
  # no 'IGNORE' here, see Data::Tools::Process::ForkPool NOTES.
  # preforking: empty handler, only to interrupt main loop sleep when a kid
  # exits, so it is replaced at once. forking: no handler, it would interrupt
  # accept wait (select) and cause false on_forking_idle() calls.
  local $SIG{ 'CHLD'  } = $self->{ 'PREFORK' } > 0 ? sub { } : 'DEFAULT';
  local $SIG{ 'HUP'   } = sub { $self->__sig_hup();       };
  local $SIG{ 'USR1'  } = sub { $self->__sig_usr1();      };
  local $SIG{ 'USR2'  } = sub { $self->__sig_usr2();      };

  srand();

  $self->{ 'PREFORK_NEXT_STAT' } = time() + 4;

  $self->on_server_begin();

  my $server_socket;

  my $sock_pkg;
  my %sock_opts;
  #cc TLS handshake is not done by accept() but by the process which handles
  #cc the connection, with TIMEOUT, see __kid_ssl_handshake(). before, a client
  #cc which connected and sent nothing blocked the whole forking server (or a
  #cc preforked kid forever), and the forking server's close of its copy of
  #cc the client socket sent SSL shutdown over the connection used by the kid.
  if( $self->ssl_in_use() )
    {
    %sock_opts = %{ $self->{ 'SSL_OPTS' } };
    $sock_opts{ 'SSL_error_trap'     } = sub { shift; $self->on_ssl_error( shift() ); };
    $sock_opts{ 'SSL_startHandshake' } = 0; #cc handshake in __kid_ssl_handshake()
    $sock_pkg = 'IO::Socket::SSL';
    }
  else
    {
    $sock_pkg = 'IO::Socket::INET';
    }

  $server_socket = $sock_pkg->new(  
                                       Proto     => 'tcp',
                                       LocalPort => $self->{ 'PORT' },
                                       Listen    => 128,
                                       ReuseAddr => 1,
                                       Blocking  => 0,

                                       %sock_opts,
                                       );

  if( ! $server_socket )
    {
    # cannot open server port
    return 100;
    }
  else
    {
    binmode( $server_socket );
    $self->{ 'SERVER_SOCKET' } = $server_socket;
    $self->on_listen_ok();
    }

  while(4)
    {
    last if $self->{ 'BREAK_MAIN_LOOP' };

    $self->__update_kids();

    if( $self->{ 'PREFORK' } > 0 )
      {
      $self->__run_prefork( $server_socket );
      sleep(4); # will be interrupted by SIGCHLD when a kid exits
      }
    else
      {  
      $self->__run_forking( $server_socket );
      # no need for sleep since, select/accept will block for a while (TIMEOUT)
      }
    }

  $self->stop_all_kids( 'TERM' );

  $self->on_server_close( $server_socket );
  close( $server_socket );
  delete $self->{ 'SERVER_SOCKET' };

  return 0;
}

sub __run_forking
{
  my $self          = shift;
  my $server_socket = shift;

  if( ! socket_can_read( $server_socket, $self->{ 'TIMEOUT' } ) )
    {
    $self->on_forking_idle();
    return '0E0';
    }

  my $client_socket = $self->__accept( $server_socket ) or return '0E0';

  binmode( $client_socket );
  # CLIENT_SOCKET is set in the kid, the server closes its copy after fork

  my $peerhost = $client_socket->peerhost();
  my $peerport = $client_socket->peerport();
  my $sockhost = $client_socket->sockhost();
  my $sockport = $client_socket->sockport();

  $self->on_accept_ok( $client_socket );

  # reap now, so MAXFORK does not count kids which exited since the last tick
  $self->__update_kids();

  my $mf = $self->{ 'MAXFORK' };
  if( $mf > 0 and $self->{ 'KIDS' } >= $mf )
    {
    $self->on_maxforked( $client_socket );
    $self->on_close( $client_socket );
    $client_socket->close();
    return;
    }

  if( $self->{ 'NOFORK' } )
    {
    # foreground, no fork, process here, the server stays server (no kid setup)
    $self->__forked_kid( $client_socket );
    return;
    }

  my $pid = fpool_fork_one( $self->{ 'POOL' }, sub { $self->__forked_kid( $client_socket ) } );
  if( ! $pid )
    {
    # fork() or socketpair() failed (process or file descriptor limits)
    $self->log( "error: fork failed: $!" );
    $self->on_close( $client_socket );
    $client_socket->close();
    return;
    }

  $self->{ 'FORKS' }++;
  $self->{ 'KIDS'  }++;
  $self->{ 'KID_PIDS' }{ $pid } = 1;
  $self->on_fork_ok( $pid );
  #cc with SSL there is no SSL session here (handshake is done in the kid), so
  #cc this close does not send SSL shutdown to the client, kid keeps working
  $client_socket->close();
  return $pid;
}

# accepts connection, calls on_accept_error() on errors. returns client socket
# or undef. accept() lost to another preforked kid (EAGAIN) or interrupted by
# signal (EINTR) is not an error, the listen socket is non-blocking.
sub __accept
{
  my $self          = shift;
  my $server_socket = shift;

  my $client_socket = $server_socket->accept();
  return $client_socket if $client_socket;
  return undef if $!{ 'EAGAIN' } or $!{ 'EWOULDBLOCK' } or $!{ 'EINTR' };

  #cc accept() is plain TCP accept also with SSL (no handshake), $! is the
  #cc error. handshake errors go only to on_ssl_error(), not reported twice
  $self->on_accept_error( "$!" );
  return undef;
}

# kid setup, common for forking and preforked kids
sub __kid_setup
{
  my $self = shift;

  $self->{ 'CHILD'  } = 1;
  delete $self->{ 'SERVER_SOCKET' };
  delete $self->{ 'KIDS' };
  delete $self->{ 'KIDS_BUSY' }; # only parent knows the busy count
  delete $self->{ 'KID_PIDS' };

  # reinstall signal handlers in the kid
  $SIG{ 'INT'   } = sub { $self->break_main_loop();   };
  $SIG{ 'TERM'  } = sub { $self->break_main_loop();   };
  $SIG{ 'HUP'   } = sub { $self->__child_sig_hup();   };
  $SIG{ 'USR1'  } = sub { $self->__child_sig_usr1();  };
  $SIG{ 'USR2'  } = sub { $self->__child_sig_usr2();  };
  # ignored here, if smb needs it, should reinstall
  $SIG{ 'CHLD'  } = 'IGNORE';

  srand();
}

# forking mode kid, runs inside fpool_fork_one(), which exits with the result.
# in NOFORK mode runs inside the server process and errors are rethrown.
sub __forked_kid
{
  my $self          = shift;
  my $client_socket = shift;

  # --------- kid here ---------
  # NOFORK runs this inside the server process, which must stay the server
  if( ! $self->{ 'NOFORK' } )
    {
    my $server_socket = $self->{ 'SERVER_SOCKET' };
    $self->__kid_setup();
    # kid does not accept, listen socket must not outlive the server
    # (restarted server could not bind the port while a kid runs)
    close( $server_socket ) if $server_socket;
    }
  $self->{ 'CLIENT_SOCKET' } = $client_socket;

  eval
    {
    $client_socket->autoflush( 1 );
    $self->on_child_start();

    $self->im_busy(); #cc busy also during SSL handshake
    #cc SSL: handshake here, moved from server accept()
    my $ok = $self->__kid_ssl_handshake( $client_socket );

    $self->on_process( $client_socket ) if $ok;
    $self->on_close( $client_socket );
    #cc failed handshake: no SSL shutdown over broken/unfinished session
    $ok ? $client_socket->close() : $client_socket->close( SSL_no_shutdown => 1 );
    $self->im_idle();

    $self->on_child_exit();
    };
  # NOFORK server does not keep closed client socket
  delete $self->{ 'CLIENT_SOCKET' } if $self->{ 'NOFORK' };
  if( $@ )
    {
    die $@ if $self->{ 'NOFORK' }; # NOFORK: error leaves run(), see NOFORK in POD
    $self->log( "error: forked pid [$$] died: $@" );
    return 255;
    }
  return 0;
  # ------- child exits here -------
}

#cc TLS handshake, done by the process which handles the connection (forked,
#cc preforked or NOFORK server), run() sets SSL_startHandshake => 0. returns
#cc true if the client socket can be used (or no SSL is used). handshake
#cc errors are reported by IO::Socket::SSL through SSL_error_trap
#cc (on_ssl_error()), timeout (TIMEOUT option) is not, so it is reported here.
sub __kid_ssl_handshake
{
  my $self          = shift;
  my $client_socket = shift;

  return 1 unless $self->ssl_in_use();
  return 1 if $client_socket->accept_SSL( Timeout => $self->{ 'TIMEOUT' } );

  #cc timeout leaves handshake unfinished (SSL_WANT_READ/WRITE). $! is not
  #cc usable, it is left EAGAIN from the non-blocking handshake tries
  my $err = $IO::Socket::SSL::SSL_ERROR;
  $self->on_ssl_error( "SSL handshake timeout" )
      if $err == IO::Socket::SSL::SSL_WANT_READ() or $err == IO::Socket::SSL::SSL_WANT_WRITE();
  return 0;
}

sub __run_prefork
{
  my $self          = shift;
  my $server_socket = shift;

  my $prefork_count = $self->{ 'PREFORK' };

  my $kk = $self->{ 'KIDS' };             # kids k'ount ;)
  my $bk = $self->get_busy_kids_count();  # busy count
  my $ik = $kk - $bk;                     # idle kids count

  # FIXME: PREFORK => 1 keeps 2 kids: 1 idle kid matches $ik <= 1 + 1/10 and
  #        one more is forked, kids which never served do not exit on idle
  my $tk = $prefork_count;
    #$tk = $kk + $prefork_count / 2 if $kk > $prefork_count and $ik < ( 1 + $prefork_count / 10 );
     $tk = $kk + $prefork_count if $ik <= ( 1 + $kk / 10 );

  my $mf = $self->{ 'MAXFORK' };
  $tk = $mf if $mf > 0 and $tk > $mf; # MAXFORK cap

  if( time() > $self->{ 'PREFORK_NEXT_STAT' } )
    {
    $self->{ 'STAT' }{ 'IDLE_FREQ' }{ int( $ik / 5 ) * 5 }++ if $bk > 0;
    $self->__prefork_print_stat() if $self->{ 'DEBUG' };
    $self->{ 'PREFORK_NEXT_STAT' } = time() + 4;
    }
  $self->log_debug( "debug: kids: $kk   busy: $bk   idle: $ik   to_fork: $tk   will_fork?: $kk < $tk" );

  while( $self->{ 'KIDS' } < $tk )
    {
    my $pid = fpool_fork_one( $self->{ 'POOL' }, sub { $self->__preforked_kid( $server_socket ) } );
    if( ! $pid )
      {
      # fork() or socketpair() failed, retry on the next main loop tick
      $self->log( "error: fork failed: $!" );
      last;
      }
    $self->{ 'FORKS' }++;
    $self->{ 'KIDS'  }++;
    $self->{ 'KID_PIDS' }{ $pid } = 1;
    $self->on_fork_ok( $pid );
    $self->{ 'STAT' }{ 'SPAWNS' }++;
    }
}

# preforked kid, runs inside fpool_fork_one(), which exits with the result
sub __preforked_kid
{
  my $self          = shift;
  my $server_socket = shift;

  # --------- child here ---------
  $self->__kid_setup();
  $self->{ 'SPTIME' } = time();

  eval
    {
    $self->on_child_start();

    $self->im_idle();

    my $kid_idle;
    while(4)
      {
      last if $self->{ 'BREAK_MAIN_LOOP' };
      if( getppid() != $self->get_parent_pid() )
        {
        $self->log( "status: preforked pid [$$] parent is gone, exiting" );
        last;
        }
      last unless $self->__run_preforked_child( $server_socket );
      $kid_idle = $self->{ 'LPTIME' } > 0 ? time() - $self->{ 'LPTIME' } : - ( time() - $self->{ 'SPTIME' } );
      last if $self->{ 'LPTIME' } > 0 and $kid_idle > $self->{ 'PX_IDLE' };

      my $tt = $0;
      $tt =~ s/ \[-?\d+\]//;
      $0 = $tt . " [$kid_idle]";
      }
    $self->on_child_exit();
    };
  if( $@ )
    {
    $self->log( "error: preforked pid [$$] died: $@" );
    return 255;
    }
  return 0;
  # ------- child exits here -------
}

sub __run_preforked_child
{
  my $self          = shift;
  my $server_socket = shift;

  if( ! socket_can_read( $server_socket, $self->{ 'TIMEOUT' } ) )
    {
    $self->on_prefork_child_idle();
    return '0E0';
    }

  my $client_socket = $self->__accept( $server_socket ) or return '0E0';

  binmode( $client_socket );
  $self->{ 'CLIENT_SOCKET' } = $client_socket;

  my $peerhost = $client_socket->peerhost();
  my $peerport = $client_socket->peerport();
  my $sockhost = $client_socket->sockhost();
  my $sockport = $client_socket->sockport();

  $self->on_accept_ok( $client_socket );

  $self->{ 'BUSY_COUNT' }++;
  $self->im_busy();
  $client_socket->autoflush( 1 );

  #cc SSL: handshake here with TIMEOUT, was in accept() without timeout,
  #cc silent clients could hold preforked kids forever
  if( ! $self->__kid_ssl_handshake( $client_socket ) )
    {
    $self->on_close( $client_socket );
    $client_socket->close( SSL_no_shutdown => 1 );
    $self->im_idle();
    return '0E0'; #cc kid keeps running, nothing processed
    }

  my $res = $self->on_process( $client_socket );
  $self->on_close( $client_socket );
  $client_socket->close();
  $self->im_idle();

  $self->{ 'LPTIME' } = time(); # last processing time
  
  return $res;
}

sub __prefork_print_stat
{
  my $self = shift;

  local $Data::Dumper::Terse = 1;

  $self->log_debug( "debug: fork pool state:\n" . fpool_stats( $self->{ 'POOL' } ) );
  $self->log_debug( "debug: stats:\n" . Dumper( $self->{ 'STAT' } ) );

  my $_c = 10;
  for my $k ( sort { $self->{ 'STAT' }{ 'IDLE_FREQ' }{ $b } <=> $self->{ 'STAT' }{ 'IDLE_FREQ' }{ $a } } keys %{ $self->{ 'STAT' }{ 'IDLE_FREQ' } } )
    {
    my $v = $self->{ 'STAT' }{ 'IDLE_FREQ' }{ $k };
    $self->log_debug( sprintf( "debug: %3d idle(s) => %3d time(s)", $k, $v ) );
    last unless $_c--;
    }
}

sub stop_all_kids
{
  my $self = shift;

  my $sig = shift || 'TERM';
  
  my $wait_time = time();
  $self->__update_kids();
  while( $self->{ 'KIDS' } and ( time() - $wait_time < 8 ) )
    {
    $self->log( "status: waiting current kids, sending $sig: " . $self->{ 'KIDS' } );
    $self->propagate_signal( $sig );
    sleep(1); # preforking: interrupted by SIGCHLD, forking: full second
    $self->__update_kids();
    }

  return 1;
}

##############################################################################

# reaps exited kids (calls on_sig_child() for each), reads kids busy/idle
# states, updates KIDS, KIDS_BUSY and KID_PIDS. parent only, does not block.
sub __update_kids
{
  my $self = shift;

  return 0 if $self->is_child();
  my $pool = $self->{ 'POOL' };

  while( my ( $cpid, $exit, $xsig, $status ) = fpool_wait_one( $pool ) )
    {
    delete $self->{ 'KID_PIDS' }{ $cpid };
    $self->on_sig_child( $cpid, $status );
    }

  $self->{ 'KIDS_BUSY' } = fpool_update_state( $pool ) || 0;
  $self->{ 'KIDS'      } = fpool_count( $pool )        || 0;

  return 1;
}

##############################################################################

sub get_server_socket
{
  my $self = shift;
  
  return exists $self->{ 'SERVER_SOCKET' } ? $self->{ 'SERVER_SOCKET' } : undef;
}

sub get_client_socket
{
  my $self = shift;
  
  return exists $self->{ 'CLIENT_SOCKET' } ? $self->{ 'CLIENT_SOCKET' } : undef;
}

# TODO: report back busy count to childs
sub get_busy_kids_count
{
  my $self = shift;
  
  return wantarray ? ( $self->{ 'KIDS_BUSY'  }, $self->{ 'KIDS'  } ) : $self->{ 'KIDS_BUSY'  };
}

sub get_kids_count
{
  my $self = shift;
  
  return $self->{ 'KIDS' };
}

sub get_parent_pid
{
  my $self = shift;
  
  return $self->{ 'PARENT_PID' };
}

sub get_kid_pids
{
  my $self = shift;

  return () if $self->is_child();
  
  return keys %{ $self->{ 'KID_PIDS' } || {} };
}

sub im_busy
{
  my $self = shift;
  
  return $self->__im_in_state( '*' );
}

sub im_idle
{
  my $self = shift;
  
  return $self->__im_in_state( '-' );
}

sub __im_in_state
{
  my $self  = shift;
  my $state = shift;

  my $ppid = $self->get_parent_pid();
  return 0 if $ppid == $$; # states are available only for kids (not in NOFORK)

  my $set_state = $state . ":" . $self->{ 'BUSY_COUNT' };

  # parent reads states on its next main loop tick
  my $res = $state eq '*' ? fpool_iam_busy() : fpool_iam_idle();

  my $tt = $0;
  $tt =~ s/ \| .+//;
  $0 = $tt . ' | ' . $set_state;
  
  return $res;
}

##############################################################################

sub break_main_loop
{
  my $self = shift;
  
  $self->{ 'BREAK_MAIN_LOOP' } = 1;
}

sub ssl_in_use
{
  my $self = shift;
  
  return $self->{ 'SSL' };
}

sub is_child
{
  my $self = shift;
  
  return $self->{ 'CHILD' };
}

sub propagate_signal
{
  my $self = shift;
  my $sig  = shift;
  
  for my $kpid ( $self->get_kid_pids() )
    {
    kill( $sig, $kpid );
    }
}

sub __sig_hup
{
  my $self = shift;

  $self->on_sig_hup();
}

sub __sig_usr1
{
  my $self = shift;

  $self->on_sig_usr1();
  $self->propagate_signal( 'USR1' ) if $self->{ 'PROP_SIGUSR' };
}

sub __sig_usr2
{
  my $self = shift;

  $self->on_sig_usr2();
  $self->propagate_signal( 'USR2' ) if $self->{ 'PROP_SIGUSR' };
}

sub __child_sig_hup
{
  my $self = shift;

  $self->on_child_sig_hup();
}

sub __child_sig_usr1
{
  my $self = shift;

  $self->on_child_sig_usr1();
}

sub __child_sig_usr2
{
  my $self = shift;

  $self->on_child_sig_usr2();
}


##############################################################################

sub on_server_begin
{
}

sub on_listen_ok
{
}

sub on_accept_error
{
}

sub on_accept_ok
{
}

sub on_fork_ok
{
}

# called when connection is accepted and processing requested on socket data
sub on_process
{
}

# called on preforked childs, when accept timeouts
sub on_prefork_child_idle
{
}

# called on forking mode parent side, when noone connects in 'TIMEOUT' seconds.
sub on_forking_idle
{
}

sub on_maxforked
{
}

# called right after fork, in the forked child, after initial setup but just before processing start
# in NOFORK mode called inside the server process
sub on_child_start
{
}

# called just before forked or preforked child exits, in NOFORK mode after each connection
sub on_child_exit
{
}

sub on_close
{
}

sub on_server_close
{
}

sub on_ssl_error
{
}

sub on_sig_child
{
}

sub on_sig_hup
{
}

sub on_sig_usr1
{
}

sub on_sig_usr2
{
}

sub on_child_sig_hup
{
}

sub on_child_sig_usr1
{
}

sub on_child_sig_usr2
{
}


##############################################################################

# copied from Net::Tools::Socket, kept here as Net::Waiter functions
# https://metacpan.org/pod/Net::Tools
# https://github.com/cade-vs/perl-net-tools

sub socket_can_write
{
  my $sock    = shift;
  my $timeout = shift;

  my $win;
  vec( $win, fileno( $sock ), 1 ) = 1;
  return select( undef, $win, undef, $timeout ) > 0;
}

sub socket_can_read
{
  my $sock    = shift;
  my $timeout = shift;

  my $rin;
  vec( $rin, fileno( $sock ), 1 ) = 1;
  return select( $rin, undef, undef, $timeout ) > 0;
}

##############################################################################

# this function is used to log messages including debug. should be reimplemented
sub log
{
  my $self = shift;
  # should be reimplemented
  print STDERR "$_\n" for @_;
}

# used for debug log messages when DEBUG is enabled
sub log_debug
{
  my $self = shift;
  return unless $self->{ 'DEBUG' };
  return $self->log( @_ );
}

##############################################################################

=pod


=head1 NAME

Net::Waiter - compact INET socket server

=head1 SYNOPSIS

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

=head1 DESCRIPTION

Net::Waiter is a base class which implements compact INET network socket server.  

It has two modes: forking (the server process accepts each connection and
forks a process to handle it) and preforking (several processes are forked
in advance and each accepts and handles connections). Forked processes are
managed by Data::Tools::Process::ForkPool and report their busy/idle state
to the server process over socket pairs.

=head1 METHODS/FUNCTIONS

=head2 new( OPTION => VALUE, ... )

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
no process is forked. The server process stays the server: is_child() is
false, server signal handlers are kept. Handlers for kids (on_child_start(),
on_process(), on_child_exit(), etc.) are called inside the server process.
Error (die) inside them is not caught and leaves run().

if SSL is enabled then additional IO::Socket::SSL options can be added:

   SSL_cert_file   => 'cert.pem',
   SSL_key_file    => 'key.pem', 
   SSL_ca_file     => 'ca.pem',
   SSL_verify_mode => 1,

for further details, check IO::Socket::SSL docs. all SSL_ options are allowed.

The SSL handshake is not done by accept() but by the process which handles
the connection (forked or preforked process, in NOFORK mode the server
process), after on_accept_ok() and on_child_start(), before on_process().
Net::Waiter sets SSL_startHandshake => 0 and calls accept_SSL(). Handshake
wait is limited to TIMEOUT seconds, so a slow or silent client does not
block the server or a preforked process.
   
=head2 run()

This executes server main loop. It will create new server socket, set
options (listen port, ssl options, etc.) then fork and call handlers along
the way.

Signal handlers set by run() (INT, TERM, CHLD, HUP, USR1, USR2) are local to
it, the previous ones are restored when run() returns.

Run returns exit code:

    0 -- ok
  100 -- cannot create server listen socket

=head2 break_main_loop()

Breaks main server loop. Calling break_main_loop() is possible from parent 
server process handler functions (see EVENT HANDLING FUNCTIONS below) but it will 
not break the main loop immediately. It will just raise flag which will stop 
when control is returned to the next server loop. INT and TERM signals call it.

Inside preforked process it makes the process exit after the current
connection.

=head2 ssl_in_use()

Returns true (1) if current setup uses SSL (useful mostly inside handlers).

=head2 is_child()

Returns true (1) if this process is client/child process (useful mostly inside handlers).
In NOFORK mode always false.

=head2 get_server_socket()

Returns server (listening) socket object. Valid in parent only, while run()
is running, otherwise returns undef.

=head2 get_client_socket()

Returns client (connected) socket object. Valid in kids after the first
accepted connection and in NOFORK mode server process while the connection is
processed, otherwise returns undef. Not set in forking server process (use
the socket argument of on_accept_ok() and on_maxforked()).

=head2 get_busy_kids_count()

Returns the count of all forked busy processes (which are already accepted connection).
In array context returns two integers: busy process count and all forked processes count.
Only the parent (server) process knows the busy count, in forked processes
it returns undef.

=head2 get_kids_count()

Returns the count of all forked processes. Available only in parent process,
in forked processes returns undef. Updated on each main loop tick.

=head2 get_kid_pids()

Returns list of forked child pids. Available only in parent processes.

=head2 get_parent_pid()

Returns the server (parent) process pid, set by run().

=head2 propagate_signal( 'SIGNAME' )

Sends signal 'SIGNAME' to all child processes.

=head2 stop_all_kids( 'SIGNAME' )

Sends signal 'SIGNAME' (defaults to TERM) to all child processes each second
until all exit, for up to 8 seconds. Called by run() at the end. Available
only in parent process.

=head2 im_busy() and im_idle()

Report busy/idle state of the current forked process to the server process.
Called by Net::Waiter around on_process(). Do nothing in the server process.

=head2 socket_can_read( $socket, $timeout ) and socket_can_write( $socket, $timeout )

Functions (not methods). Return true if $socket is ready for reading
(writing) within $timeout seconds.

=head1 EVENT HANDLING FUNCTIONS

All of the following methods are empty in the base implementation and are
expected to be reimplemented. The list order below is chronological but the
most important function which must be reimplemented is on_process().

=head2 on_server_begin()

Called by run() at start, after signal handlers setup, before listen socket
is created.

=head2 on_listen_ok()

Called when listen socket is ready but no connection is accepted yet.

=head2 on_accept_error( $error )

Called if there is an error with accepting connections. Gets error message
as 1st argument. Accept lost to another preforked process or interrupted by
a signal is not reported.

=head2 on_accept_ok( $client_socket )

Called when new connection is accepted without error. In forking mode called
in the server process, in PREFORK mode in the preforked process.

With SSL the SSL handshake is not done yet here (in all modes, see SSL
above), the socket must not be read or written. The same applies to
on_maxforked().

=head2 on_fork_ok( $child_pid )

Called when new process is forked. This will be executed inside the server
(parent) process and will have forked (child) process pid as 1st argument.

=head2 on_process( $client_socket )

Called when socket is ready to be used. This is the place where the actual
work must be done. It must be reimplemented.

In PREFORK mode the return value controls the preforked process: true keeps
it running and accepting next connections, false makes it exit after this
connection. The base implementation returns false. Return value is ignored
in forking mode, where each process handles single connection.

=head2 on_prefork_child_idle

Called on preforked childs, when accept timeouts (see 'TIMEOUT' option).

=head2 on_forking_idle

Called on forking mode parent, when accept timeouts (see 'TIMEOUT' option).

=head2 on_maxforked( $client_socket )

Called if client socket is accepted but MAXFORK count reached. This can be
used to advise the situation over the socket (not with SSL, see
on_accept_ok()) and will be called right before client socket close.

note: this handler is only used for FORKING server. preforked servers will
not accept the socket at all if MAXFORK has been reached. the reason is that
forking server may release child process during the accept() call.

=head2 on_child_start()

Called right after fork, in the forked child, after initial setup but just before processing start.
In NOFORK mode called inside the server process for each connection.

=head2 on_child_exit()

Called inside a child, just before forked or preforked child exits.
In NOFORK mode called inside the server process after each connection.

=head2 on_close( $client_socket )

Called right before client socket will be closed, after on_process().
In forking server it is also called inside the server process when MAXFORK
has been reached (after on_maxforked()) and when fork fails.

=head2 on_server_close()

Called right before server (listen) socket is closed (i.e. when main loop 
is interrupted). This is the last handler to be called on each run().

=head2 on_ssl_error( $ssl_handshake_error )

Called when SSL handshake or other error encountered. Gets error message as 1st argument.
Called in the process which handles the connection (forked or preforked
process, in NOFORK mode the server process), also on handshake timeout
("SSL handshake timeout"). on_process() is not called for such connection,
on_close() is.

=head2 on_sig_child( $child_pid, $wait_status )

Called when child/client process finishes. It executes only inside the parent/server
process and gets child pid as 1st argument and its wait status ($?) as 2nd.
It is called from the main loop when the child is reaped, not from the
SIGCHLD signal handler. In forking mode children are reaped on each accepted
connection and at least every TIMEOUT seconds. In PREFORK mode right after
child exits (SIGCHLD interrupts main loop sleep) and at least every 4 seconds.

=head2 on_sig_hup()

Called when server process receives HUP signal.

=head2 on_sig_usr1()

Called when server process receives USR1 signal.

=head2 on_sig_usr2()

Called when server process receives USR2 signal.
                                                                                        
=head2 on_child_sig_hup()

Called when forked (child) process receives HUP signal.

=head2 on_child_sig_usr1()

Called when forked (child) process receives USR1 signal.

=head2 on_child_sig_usr2()

Called when forked (child) process receives USR2 signal.

=head2 log() and log_debug()

Called when Waiter prints (debug) messages. Should be reimplemented to use
specific log facility. By default it prints messages to STDERR. Can be
reimplemented empty to supress any messages.
                                                                                        
=head1 NOTES

in PREFORK mode, fixed initial number of processes will be forked. each will
accept socket and wait for connection. when all or almost all are busy, the
server forks PREFORK more, up to MAXFORK. if a process which already handled
connection waits for the next one longer than a limit (default to 31
seconds, see PX_IDLE option above) the process will exit and main process
will decide if new one should be forked or not. processes which have not
handled any connection yet do not exit on idle.

PREFORK process count may momentarily fall under the initial/lower count limit 
if several processes exit on idle.

the server process notices busy/idle state changes on its next main loop
tick (up to 4 seconds in PREFORK mode).

SIG_CHLD handler defaults to IGNORE in child processes. 
whoever forks further here, should reinstall signal handler if needed. 

run() sets SIG_CHLD in the server process: empty handler in PREFORK mode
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

=head1 TODO

  (more docs)

=head1 REQUIRED MODULES

Net::Waiter tries to use as few modules as possible. Currently only those
modules are in use:

    * IO::Socket::INET;
    * Data::Tools::Process::ForkPool 1.61 (Data-Tools-Process)
    * Data::Dumper;
    * IO::Socket::SSL (only if SSL is used)

=head1 DEMO

For demo server check 'demo' directory in the source tar package or at the
GITHUB repository:

  https://github.com/cade-vs/perl-net-waiter/tree/master/demo  

=head1 GITHUB REPOSITORY

  https://github.com/cade-vs/perl-net-waiter

  git@github.com:cade-vs/perl-net-waiter.git

  git clone https://github.com/cade-vs/perl-net-waiter.git
  
=head1 AUTHOR

  Vladi Belperchinov-Shabanski "Cade"

  <cade@noxrun.com> <cade@bis.bg> <cade@cpan.org>

  http://cade.noxrun.com

=head1 LICENSE

GPL v2, see COPYING file for full license text.

=cut

##############################################################################
1;
