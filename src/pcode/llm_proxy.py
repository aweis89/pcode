"""ChatGPT plan inference. Never borrow API keys or Codex CLI credentials."""

import asyncio
from pathlib import Path

import httpx2
from openai import omit
from pydantic_ai.models import get_user_agent
from pydantic_ai.models.openai import OpenAIResponsesModel
from pydantic_ai.native_tools import WebSearchTool
from pydantic_ai.profiles import merge_profile
from pydantic_ai.profiles.openai import OpenAIModelProfile
from pydantic_ai.profiles.openai_codex import openai_codex_model_profile
from pydantic_ai.providers.openai import OpenAIProvider

BASE_URL = "https://api.openai.com/v1"


class PlanAuth(httpx2.Auth):
    def __init__(self, path: Path):
        self.path = path

    async def async_auth_flow(self, request):
        from pcode.codex_login import access_token

        # The SDK client is also accessible to metadata and file helpers. Never
        # send a plan token to other destinations, even on the same origin.
        if str(request.url) not in {f"{BASE_URL}/models", f"{BASE_URL}/responses"}:
            request.headers.pop("Authorization", None)
            yield request
            return
        token = await access_token(self.path)
        request.headers["Authorization"] = f"Bearer {token}"
        response = yield request
        if response.status_code == 401:
            await response.aclose()
            fresh = await access_token(self.path, rejected=token)
            request.headers["Authorization"] = f"Bearer {fresh}"
            response = yield request
        if response.status_code == 429:
            await self._stop_at_usage_limit(response)
        elif response.status_code == 200 and request.method == "POST":
            from pcode.auto_model import clear_limited

            await asyncio.to_thread(clear_limited, "openai-codex")

    async def _stop_at_usage_limit(self, response) -> None:
        """Keep the SDK from resending to a used-up plan, and Auto from picking it again."""
        from pcode.auto_model import mark_limited
        from pcode.diagnostics import PLAN_LIMIT_CODE

        if PLAN_LIMIT_CODE.encode() not in await response.aread():
            return
        response.headers["x-should-retry"] = "false"
        await asyncio.to_thread(mark_limited, "openai-codex")


class ChatGPTProvider(OpenAIProvider):
    """Dedicated client, including across repeated agent runs."""

    credential_env_vars = ()

    @property
    def name(self) -> str:
        return "openai-codex"

    @staticmethod
    def model_profile(model_name: str):
        # The subscription dialect already requires streaming, store=false and
        # omits sampling, output limits, caching markers and token counting.
        return merge_profile(
            OpenAIProvider.model_profile(model_name),
            openai_codex_model_profile(model_name),
            OpenAIModelProfile(
                openai_system_prompt_role="developer",
                openai_responses_supports_websocket=False,
                supported_native_tools=frozenset({WebSearchTool}),
                tool_deferral_mode=None,
                deprecation=None,
            ),
        )

    def __init__(self, proxy: str = "", *, path: Path | None = None):
        from pcode.codex_login import credentials_path

        if proxy:
            try:
                url = httpx2.URL(proxy)
                if url.scheme not in {"http", "https"} or not url.host:
                    raise ValueError
            except ValueError, httpx2.InvalidURL:
                raise ValueError(
                    "PCODE_LLM_PROXY must be a valid http:// or https:// proxy URL"
                ) from None
        self._proxy_url = proxy
        self._auth = PlanAuth(path or credentials_path())
        client = self._create_http_client()
        # Nonempty placeholder prevents the SDK from reading OPENAI_API_KEY.
        super().__init__(api_key="unused", base_url=BASE_URL, http_client=client)
        self.client.organization = self.client.project = None
        self._own_http_client = client
        self._http_client_factory = self._create_http_client

    def _new_http_client(self) -> httpx2.AsyncClient:
        return httpx2.AsyncClient(
            proxy=self._proxy_url or None,
            trust_env=False,
            timeout=httpx2.Timeout(600, connect=5),
            headers={"User-Agent": get_user_agent()},
        )

    def _create_http_client(self) -> httpx2.AsyncClient:
        client = self._new_http_client()
        client.auth = self._auth
        self._http_client = client
        return client


class ChatGPTModel(OpenAIResponsesModel):
    def _prepare_responses_settings(self, messages, model_settings):
        # Requests of one conversation share a prefix; the key routes them to its cache.
        conversation = next(
            (m.conversation_id for m in reversed(messages) if m.conversation_id), ""
        )
        if conversation:
            model_settings.setdefault("openai_prompt_cache_key", conversation)
        return model_settings

    async def _build_responses_request_params(
        self, messages, model_settings, model_request_parameters, profile
    ):
        params = await super()._build_responses_request_params(
            messages, model_settings, model_request_parameters, profile
        )
        # SIWC accepts function definitions as developer additional_tools items,
        # not ungrouped top-level tools. Keep native web search at the top level.
        if params.tools:
            functions = [tool for tool in params.tools if tool["type"] in ("function", "custom")]
            if functions:
                params.input.insert(
                    0, {"type": "additional_tools", "role": "developer", "tools": functions}
                )
                params.tools = [tool for tool in params.tools if tool not in functions] or omit
        return params
