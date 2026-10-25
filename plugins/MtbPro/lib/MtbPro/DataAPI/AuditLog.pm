package MtbPro::DataAPI::AuditLog;

# 監査ログを読む口。システム管理者だけ。
#
# **消す口は作らない。** 監査ログを API から消せると、問題のある操作をした
# 当人がその跡を消せてしまう。消えるのは保持期間を過ぎたものだけ。

use strict;
use warnings;

use MT::Util ();
use MtbPro::Audit ();
use MtbPro::Util qw(require_superuser bool);

my $MAX_LIMIT = 1000;

sub _resource {
    my ($log) = @_;
    # 列の読み出しは、値が空だとリストのコンテキストで空リストを返す。ハッシュの
    # 中に並べると要素が1つずつずれる（error に "result" が入った）ので scalar にする。
    my $json = sub {
        my $v = shift;
        return undef unless defined $v && length $v;
        my $d = eval { MT::Util::from_json($v) };
        defined $d ? $d : $v;
    };
    +{  id          => $log->id + 0,
        createdAt   => MtbPro::Audit::utc_iso( scalar $log->created_on ),
        siteId      => defined $log->blog_id ? $log->blog_id + 0 : undef,
        userId      => defined $log->author_id ? $log->author_id + 0 : undef,
        userName    => scalar $log->author_name,
        endpoint    => scalar $log->endpoint_id,
        method      => scalar $log->method,
        path        => scalar $log->path,
        params      => $json->( $log->params ) || {},
        files       => $json->( $log->files ) || [],
        status      => $log->status + 0,
        completed   => $log->status ? \1 : \0,
        error       => scalar $log->error_message,
        result      => scalar $log->result_ref,
        ip          => scalar $log->ip,
        userAgent   => scalar $log->user_agent,
        note        => scalar $log->note,
        durationMs  => defined $log->duration_ms ? $log->duration_ms + 0 : undef,
    };
}

# 日付は 2026-10-25 か 2026-10-25T09:00:00（+09:00 などの時差つきも可）。
# 監査ログの created_on は UTC なので、時刻を UTC に直してから比べる。
#
# 時差の無い指定は MT のタイムゾーン（DefaultTimezone）の時刻として読む。
# 人もエージェントも「今日」を現地の日付で打つので、UTC として読むと
# 日本時間の 0〜9 時の操作が前日に落ちる（実地テストで今日の分が0件になった）。
# 日付だけの until はその日の終わりまで含める（--since と --until に同じ日を
# 渡して1日分が取れるように）。
sub _ts {
    my ( $app, $name ) = @_;
    my $v = $app->param($name);
    return ( 1, undef ) unless defined $v && length $v;
    my $epoch = MtbPro::Audit::parse_iso( $v, _default_offset() );
    return ( 0, $app->error( qq{A parameter "$name" must be a date (2026-10-25 or 2026-10-25T09:00:00+09:00).}, 400 ) )
        unless $epoch;
    $epoch += 86399 if $name eq 'until' && $v =~ /\A\s*\d{4}-\d{2}-\d{2}\s*\z/;
    ( 1, MtbPro::Audit::utc_ts($epoch) );
}

sub _default_offset {
    my $tz = MT->config->DefaultTimezone;
    defined $tz && $tz =~ /\A[+-]?\d+(?:\.\d+)?\z/ ? $tz : 0;
}

sub list {
    my ( $app, $endpoint ) = @_;
    require_superuser($app) or return;
    my $model = MT->model('mtbpro_audit');

    my ( %terms, %range );
    my ( $ok, $since ) = _ts( $app, 'since' );
    return unless $ok;
    ( $ok, my $until ) = _ts( $app, 'until' );
    return unless $ok;
    if ( $since && $until ) { $terms{created_on} = [ $since, $until ]; %range = ( range_incl => { created_on => 1 } ) }
    elsif ($since)          { $terms{created_on} = { '>=' => $since } }
    elsif ($until)          { $terms{created_on} = { '<=' => $until } }

    for my $p ( [ userId => 'author_id' ], [ siteId => 'blog_id' ], [ status => 'status' ] ) {
        my $v = $app->param( $p->[0] );
        next unless defined $v && length $v;
        return $app->error( qq{A parameter "$p->[0]" must be a number.}, 400 ) unless $v =~ /\A\d+\z/;
        $terms{ $p->[1] } = $v;
    }
    if ( defined( my $v = $app->param('userName') ) ) { $terms{author_name} = $v if length $v }
    if ( defined( my $v = $app->param('endpoint') ) ) { $terms{endpoint_id} = $v if length $v }
    if ( defined( my $v = $app->param('method') ) )   { $terms{method}      = uc $v if length $v }
    if ( defined( my $v = $app->param('note') ) )     { $terms{note}        = { like => '%' . $v . '%' } if length $v }

    # 監査ログを読んだ記録は、既定では一覧に出さない。読むたびに1行増えるので、
    # 入れたままだとページを繰る間に行がずれて重複する（--all で総数 15 に
    # 21 件が返った）。見たいときは endpoint で指定するか includeAuditReads=true。
    my $include_reads = bool( scalar $app->param('includeAuditReads') );
    $terms{endpoint_id} = { not => [ 'list_audit_logs', 'get_audit_log' ] }
        unless exists $terms{endpoint_id} || $include_reads;

    # failed=true は「成功（200）以外」。完了しなかった（status 0）ものも含む。
    my $failed = bool( scalar $app->param('failed') );
    $terms{status} = { not => 200 } if $failed && !exists $terms{status};

    my $limit  = $app->param('limit');
    my $offset = $app->param('offset');
    $limit  = 50 unless defined $limit  && $limit  =~ /\A\d+\z/;
    $offset = 0  unless defined $offset && $offset =~ /\A\d+\z/;
    $limit = $MAX_LIMIT if $limit > $MAX_LIMIT;
    my $order = lc( scalar( $app->param('sortOrder') ) || 'descend' ) eq 'ascend' ? 'ascend' : 'descend';

    my $total = $model->count( \%terms, {%range} );
    my @logs  = $model->load( \%terms, { %range, sort => 'id', direction => $order, limit => $limit, offset => $offset } );
    # どう解釈したかを返す。時差の無い指定を打った人が、範囲を確かめられるように。
    my %applied;
    $applied{since} = MtbPro::Audit::utc_iso($since) if $since;
    $applied{until} = MtbPro::Audit::utc_iso($until) if $until;
    +{  totalResults => $total + 0,
        items        => [ map { _resource($_) } @logs ],
        ( %applied ? ( range => \%applied ) : () ),
    };
}

sub get {
    my ( $app, $endpoint ) = @_;
    require_superuser($app) or return;
    my $id = $app->param('audit_log_id');
    my $log = defined $id && $id =~ /\A\d+\z/ ? MT->model('mtbpro_audit')->load($id) : undef;
    return $app->error( 'Audit log not found', 404 ) unless $log;
    _resource($log);
}

1;
