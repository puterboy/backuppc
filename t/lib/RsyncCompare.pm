#
# Helpers for the tests that compare BackupPC::Xfer::GDrive::Filter with rsync.
#
# Copyright (C) 2026  Jeff Kosowsky
# License: GNU General Public License, version 3 or later.  See LICENSE.
#
package RsyncCompare;

use strict;
use warnings;
use Cwd qw(getcwd);
use Exporter qw(import);

our @EXPORT_OK = qw(haveRsync rsyncList moduleList);

sub haveRsync
{
    return system("rsync --version >/dev/null 2>&1") == 0;
}

#
# The files below $src that rsync would transfer, or undef if it rejects the
# rules.  $empty is an empty folder, used as the destination of a dry run.
#
# BackupPC always uses --delete-excluded, which makes the rules apply only to
# the sending side.  rsync's receiver still repeats a "/" rule as a safety
# check, using the folder that rsync was started in, so it must run in the
# source folder for both sides to compare the same path.
#
sub rsyncList
{
    my($src, $empty, @args) = @_;
    my $cwd = getcwd();

    chdir($src) || die("$src: $!");
    open(my $fh, "-|", "rsync", "-rn8", "--delete", "--delete-excluded", "--out-format=%n", @args, "$src/", "$empty/")
      || die($!);
    chomp(my @list = <$fh>);
    my $ok = close($fh);
    chdir($cwd) || die("$cwd: $!");
    return if ( !$ok );

    @list = grep { !/^deleting / } @list;
    s{/$}{} foreach ( @list );
    return [sort(grep { $_ ne "." } @list)];
}

#
# The files that the module includes, without entering excluded folders.
# %$isDir has every path, with a true value for a folder.
#
sub moduleList
{
    my($filter, $isDir) = @_;
    my(@list, %out);

    #
    # A folder sorts before its contents, so its result is known in time
    #
    foreach my $path ( sort(keys(%$isDir)) ) {
        my($parent) = $path =~ m{(.*)/}s;
        if ( defined($parent) && $out{$parent} || $filter->excluded($path, $isDir->{$path}) ) {
            $out{$path} = 1;
        } else {
            push(@list, $path);
        }
    }
    return [sort(@list)];
}

1;
