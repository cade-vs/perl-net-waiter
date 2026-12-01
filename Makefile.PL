use ExtUtils::MakeMaker;

WriteMakefile(

  NAME            => 'Net::Waiter',
  VERSION_FROM    => 'lib/Net/Waiter.pm',
  ABSTRACT_FROM   => 'lib/Net/Waiter.pm',
  AUTHOR          => 'Vladi Belperchinov-Shabanski "Cade" <cade@cpan.org>',
  LICENSE         => 'gpl_2',
  PREREQ_PM       => {
                     'Data::Tools::Process::ForkPool' => '1.61',
                     },
  META_MERGE      => {
                     'meta-spec'     => { 
                                        version => 2 
                                        },
                      
                     resources       => {
                                        repository => {
                                                      type => 'git',
                                                      url  => 'https://github.com/cade-vs/perl-net-waiter.git',
                                                      web  => 'https://github.com/cade-vs/perl-net-waiter',
                                                      },
                                        },
                     },
);
