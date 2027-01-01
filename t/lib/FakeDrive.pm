#
# A simulated Google Drive, for tests.
#
# It takes the place of HTTP::Tiny and answers the requests that the Google
# Drive transport sends, from a tree of items in memory.  It understands only
# the searches that the transport uses, and dies if it gets another one.
#
# Copyright (C) 2026  Jeff Kosowsky
# License: GNU General Public License, version 3 or later.  See LICENSE.
#
package FakeDrive;

use strict;
use warnings;
use Compress::Zlib ();
use HTTP::Tiny;
use JSON::PP;

use constant GOOGLE => "application/vnd.google-apps.";

#
# Options:
#
#   pageSize  items per page (3, so that every test reads several pages)
#   before    function called with each request before it is answered, as
#             ($drive, $path, $parameters).  It can change the Drive, or return
#             an answer, [status, content], to give instead.
#
sub new
{
    my($class, %options) = @_;
    my $drive = bless {
        pageSize => 3,
        before   => sub { },
        %options,
        items    => {},
        changes  => [],
        requests => [],
        clock    => 1_500_000_000,
    }, $class;
    $drive->add("ROOT", undef, "My Drive", "folder");
    $drive->{changes} = [];
    return $drive;
}

#
# Add an item.  $type is "folder", another Google type such as "document", or
# undef for an ordinary file.  Its age follows the order of adding.
#
sub add
{
    my($drive, $id, $parent, $name, $type, %more) = @_;
    my $time = _time($drive->{clock} += 60);

    $drive->{items}{$id} = {
        id           => $id,
        name         => $name,
        mimeType     => $type ? GOOGLE . $type : "application/octet-stream",
        createdTime  => $time,
        modifiedTime => $time,
        trashed      => JSON::PP::false,
        ownedByMe    => JSON::PP::true,
        defined($parent) ? (parents => [$parent]) : (),
        $type ? () : (size => "5", md5Checksum => "5d41402abc4b2a76b9719d911017c592"),
        %more,
    };
    return $drive->_changed($id);
}

#
# Change the metadata of an item, or delete it if there is none
#
sub change
{
    my($drive, $id, %fields) = @_;

    if ( %fields ) {
        $drive->{items}{$id} = {%{$drive->{items}{$id}}, %fields};
    } else {
        delete($drive->{items}{$id});
    }
    return $drive->_changed($id);
}

#
# The requests so far, as [path, parameters, headers], without the logins
#
sub requests { return @{$_[0]{requests}} }

sub www_form_urlencode { shift; return HTTP::Tiny->new->www_form_urlencode(@_) }

sub request
{
    my($drive, $method, $url, $options) = @_;

    return _answer(200, {access_token => "ACCESS", expires_in => 3600, scope => "x"}) if ( $url =~ /token$/ );
    my($path, $query) = $url =~ m{^https://www\.googleapis\.com/drive/v3/([^?]*)\??(.*)} or die("Bad address $url\n");
    my %param;
    foreach my $pair ( split(/&/, $query) ) {
        my($name, $value) = map { my $part = $_; $part =~ tr/+/ /; $part =~ s/%(..)/chr(hex($1))/ge; $part }
          split(/=/, $pair, 2);
        $param{$name} = $value;
    }
    push(@{$drive->{requests}}, [$path, \%param, $options->{headers}]);
    my $instead = $drive->{before}->($drive, $path, \%param);
    return _answer(@$instead) if ( ref($instead) eq "ARRAY" );

    return _answer(200, {startPageToken => "C" . @{$drive->{changes}}}) if ( $path eq "changes/startPageToken" );
    if ( $path eq "changes" ) {
        my $from = substr($param{pageToken}, 1);
        my @ids = @{$drive->{changes}}[$from .. $#{$drive->{changes}}];
        return $drive->_page(
            "changes", \%param, $from, "C",
            map { {fileId => $_, $drive->{items}{$_} ? (file => $drive->{items}{$_}) : ()} } @ids
        );
    }
    if ( $path eq "files" ) {
        my $from = substr($param{pageToken} // "L0", 1);
        my @found = grep { $drive->_matches($_, $param{q}) } map { $drive->{items}{$_} } sort(keys(%{$drive->{items}}));
        return $drive->_page("files", \%param, $from, "L", @found[$from .. $#found]);
    }
    my($id) = $path =~ m{^files/(.+)$} or die("Unknown request $path\n");
    $id = "ROOT" if ( $id eq "root" );
    return $drive->{items}{$id} ? _answer(200, $drive->{items}{$id}) : _notFound($id);
}

###########################################################################

sub _changed
{
    my($drive, $id) = @_;
    push(@{$drive->{changes}}, $id);
    return $drive;
}

sub _page
{
    my($drive, $field, $param, $from, $letter, @items) = @_;
    my $size = $drive->{pageSize};
    my $more = @items > $size;
    @items = @items[0 .. $size - 1] if ( $more );
    return _answer(200, {$field => \@items, $more ? (nextPageToken => $letter . ($from + $size)) : ()});
}

sub _matches
{
    my($drive, $item, $search) = @_;

    return 0 if ( $item->{trashed} );
    return $item->{ownedByMe} if ( $search eq "'me' in owners and trashed = false" );
    my($parents) = $search =~ /^\((.*)\) and trashed = false$/ or die("Unknown search: $search\n");
    my %parent = map { /^'(.*)' in parents$/ ? ($1 => 1) : die("Unknown search: $search\n") } split(/ or /, $parents);
    return scalar(grep { $parent{$_} } @{$item->{parents} || []});
}

sub _notFound
{
    my($id) = @_;
    my %error = (code => 404, message => "File not found: $id.", errors => [{reason => "notFound"}]);
    return _answer(404, {error => \%error});
}

#
# Answers are compressed, as Google's are
#
sub _answer
{
    my($status, $content) = @_;
    return {
        status  => $status,
        success => $status < 300,
        reason  => "",
        headers => {"content-encoding" => "gzip"},
        content => Compress::Zlib::memGzip(JSON::PP->new->utf8->encode($content)),
    };
}

sub _time
{
    my($sec, $min, $hour, $day, $month, $year) = gmtime($_[0]);
    return sprintf("%04d-%02d-%02dT%02d:%02d:%02d.123Z", $year + 1900, $month + 1, $day, $hour, $min, $sec);
}

1;
