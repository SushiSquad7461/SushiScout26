"""Sends Cloud Function errors to Sentry.

An error report holds the error's type, the stack, the function's name, and
the HTTP status of a Google API error. It does not hold error text, local
variables, request data, or log lines. Those can quote an invite code, an
email address, or a value that a scout typed. The full text stays in the
Firebase logs. The app follows the same rule (frontend/lib/core/logger.dart).

So the SDK runs with no integrations: it sends only what this module hands
it. firebase-functions logs each crash with its text, and the logging
integration would send that line.
"""

import functools
import os

import sentry_sdk
from firebase_functions import https_fn


def init(*, transport=None) -> None:
    """Turn Sentry on, if this process is a function and has a DSN.

    `transport` is for tests."""
    emulated = os.environ.get('FUNCTIONS_EMULATOR') == 'true'
    # Not SENTRY_DSN. A developer saves that one for app builds.
    dsn = os.environ.get('SENTRY_FUNCTIONS_DSN')
    # K_SERVICE is set in the cloud. A test run must not send events.
    if not dsn or not (emulated or os.environ.get('K_SERVICE')):
        return

    sentry_sdk.init(
        dsn=dsn,
        transport=transport,
        environment='development' if emulated else 'production',
        default_integrations=False,
        auto_enabling_integrations=False,
        max_breadcrumbs=0,
        server_name='',
        data_collection={
            'user_info': False,
            'http_bodies': [],
            'stack_frame_variables': False,
        },
        before_send=_drop_error_text,
    )


def _drop_error_text(event, hint):
    event.pop('breadcrumbs', None)
    for value in (event.get('exception') or {}).get('values') or []:
        value['value'] = ''
    return event


def report(error: BaseException, **tags: str) -> None:
    """Send one error that the caller handled or will raise."""
    with sentry_sdk.new_scope() as scope:
        for key, value in tags.items():
            scope.set_tag(key, value)
        status = getattr(getattr(error, 'resp', None), 'status', None)
        if status is not None:
            scope.set_tag('http_status', str(status))
        sentry_sdk.capture_exception(error)


def monitored(function):
    """Report the errors that a Cloud Function raises.

    Put this below the Firebase decorator. The framework catches each error of
    a callable, so Sentry must see it first. An HttpsError is a normal refusal,
    for example a wrong invite code. Only its INTERNAL code means a fault."""
    @functools.wraps(function)
    def wrapper(*args, **kwargs):
        try:
            return function(*args, **kwargs)
        except Exception as e:
            if (not isinstance(e, https_fn.HttpsError)
                    or e.code == https_fn.FunctionsErrorCode.INTERNAL):
                # Sentry drops a tag with the name `function`.
                report(e, cloud_function=function.__name__)
            raise
        finally:
            # The instance can lose its CPU when the request ends. This returns
            # at once when no report waits.
            sentry_sdk.flush(timeout=2)

    wrapper.is_monitored = True
    return wrapper
