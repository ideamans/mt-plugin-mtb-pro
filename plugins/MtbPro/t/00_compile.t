#!/usr/bin/perl
# モジュールが読み込めて、プラグインとして登録されていること。
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../../t/lib";    # MT 本体の t/lib
use Test::More;
use MT::Test::Env;
our $test_env;

BEGIN {
    $test_env = MT::Test::Env->new;
    $ENV{MT_CONFIG} = $test_env->config_file;
}

use MT;
my $mt = MT->instance;

for my $module (qw(
    MtbPro::Util MtbPro::OpenAPI MtbPro::Audit MtbPro::AuditLog
    MtbPro::DataAPI::Author MtbPro::DataAPI::Theme MtbPro::DataAPI::BlockEditor
    MtbPro::DataAPI::Access MtbPro::DataAPI::File MtbPro::DataAPI::AuditLog
    MtbPro::DataAPI::Directory MtbPro::DataAPI::UserBulk MtbPro::DataAPI::ObjectSync MtbPro::Policy
    ))
{
    use_ok($module);
}

ok( MT->component('MtbPro'), 'MtbPro はプラグインとして登録されている' );
ok( MT->model('mtbpro_audit'), '監査ログのモデルがある' );

# 25 本のエンドポイントが登録され、それぞれ OpenAPI の定義を返すこと
my @endpoints = @{ MT->component('MtbPro')->registry( 'applications', 'data_api', 'endpoints' ) || [] };
is( scalar @endpoints, 25, "MtbPro のエンドポイントは 25 本" );
for my $ep (@endpoints) {
    my ($sub) = $ep->{openapi_handler} =~ /::(spec_\w+)$/;
    ok( MtbPro::OpenAPI->can($sub), "$ep->{id} の OpenAPI 定義がある" );
}

done_testing;
