#
# A stand-in for HTTP::Tiny that gives prepared answers, for tests.
#
# Each answer is [status, content, headers].  Content that is a reference is
# sent as JSON.  A function as answer is called with the request instead.
#
# Copyright (C) 2026  Jeff Kosowsky
# License: GNU General Public License, version 3 or later.  See LICENSE.
#
package FakeHttp;

use strict;
use warnings;
use HTTP::Tiny;
use JSON::PP;

sub new
{
    my($class, @answers) = @_;
    return bless {answers => [@answers], sent => []}, $class;
}

sub www_form_urlencode { shift; return HTTP::Tiny->new->www_form_urlencode(@_) }

sub request
{
    my($http, $method, $url, $options) = @_;
    push(@{$http->{sent}}, {method => $method, url => $url, options => $options});
    my $answer = shift(@{$http->{answers}}) // die("Unexpected request: $method $url\n");
    $answer = $answer->($method, $url, $options) if ( ref($answer) eq "CODE" );
    my($status, $content, $headers) = @$answer;
    return {
        status  => $status,
        success => $status >= 200 && $status < 300,
        content => ref($content) ? JSON::PP->new->utf8->encode($content) : $content,
        headers => $headers || {},
        reason => "",
    };
}

#
# The requests so far, each {method, url, options}
#
sub sent { return @{$_[0]{sent}} }

1;
