<?php
// SPDX-License-Identifier: EUPL-1.2
// Nep-WOPI-host voor measure-collabora.sh (router voor `php -S`). Beantwoordt
// CheckFileInfo en GetFile voor bestand 1 en logt elk verzoek met de Host-header
// op stderr, zodat de meting kan zien of coolwsd hem heeft aangeroepen.
$path = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
error_log('WOPI-REQUEST ' . $_SERVER['REQUEST_METHOD'] . ' ' . $path . ' host=' . ($_SERVER['HTTP_HOST'] ?? ''));
if ($path === '/wopi/files/1') {
    header('Content-Type: application/json');
    echo json_encode([
        'BaseFileName' => 'test.odt',
        'Size' => 0,
        'OwnerId' => 'meting',
        'UserId' => 'meting',
        'UserFriendlyName' => 'meting',
        'Version' => '1',
        'UserCanWrite' => false,
    ]);
    return true;
}
if ($path === '/wopi/files/1/contents') {
    header('Content-Type: application/octet-stream');
    return true;
}
http_response_code(404);
return true;
