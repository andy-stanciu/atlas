from speaker_service import SpeakerService
import logging
from flask import Flask, jsonify, request
from config import HOST, PORT, SCHEDULER_INTERVAL_SECONDS, TOOLS_PATH
from lights import LightService
from registry import ToolRegistry
from repository import Repository
from scheduler import Scheduler
from services import AtlasService
from music import MusicService


def create_app():
    class SuppressSpeechPollLogs(logging.Filter):
        def filter(self, record: logging.LogRecord) -> bool:
            message = record.getMessage()
            return not (
                '"GET /speech/next HTTP/1.1" 200' in message
                or ('/audio HTTP/1.1" 200' in message)
            )

    app = Flask(__name__)
    logger = logging.getLogger("werkzeug")
    logger.addFilter(SuppressSpeechPollLogs())

    repository = Repository()
    repository.initialize()
    speaker_service = SpeakerService(repository)
    music = MusicService()
    lights = LightService()
    service = AtlasService(repository)
    registry = ToolRegistry(TOOLS_PATH, service, lights, music, speaker_service)
    scheduler = Scheduler(repository, lights, SCHEDULER_INTERVAL_SECONDS)

    app.extensions["repository"] = repository
    app.extensions["registry"] = registry
    app.extensions["scheduler"] = scheduler
    app.extensions["speaker_service"] = speaker_service

    @app.get("/health")
    def health():
        return jsonify(ok=True)

    @app.get("/tools")
    def tools():
        return jsonify(tools=registry.tools)

    @app.post("/tools/call")
    def call_tool():
        payload = request.get_json(silent=True)

        if not isinstance(payload, dict):
            return jsonify(ok=False, error="Request body must be a JSON object."), 400

        name = payload.get("name")
        arguments = payload.get("arguments", {})
        app.logger.info("tool invocation: %s %s", name, arguments)

        if not isinstance(name, str) or not name.strip():
            return jsonify(ok=False, error="name must be a non-empty string."), 400

        result = registry.run(
            name.strip(), arguments, payload.get("speaker_session")
        )
        app.logger.info("tool result: %s %s", name, result)
        return jsonify(result)

    @app.get("/speech/next")
    def next_speech():
        return jsonify(ok=True, speech=repository.next_speech())

    @app.post("/speech/announcement/<int:speech_id>/delivered")
    def announcement_delivered(speech_id):
        if repository.deliver_announcement(speech_id):
            return jsonify(ok=True, speech_id=speech_id, status="delivered")
        return jsonify(ok=False, error="Active announcement was not found."), 404

    @app.get("/speaker/profiles")
    def speaker_profiles():
        return jsonify(ok=True, profiles=speaker_service.list_profiles())

    @app.post("/speaker/sessions/<session_id>/voices/<int:voice>/asked")
    def speaker_name_asked(session_id, voice):
        if speaker_service.mark_name_asked(session_id, voice):
            return jsonify(ok=True)
        return jsonify(ok=False, error="That voice was not found."), 404

    @app.post("/speaker/sessions/<session_id>/segments/<int:segment_id>/audio")
    def speaker_audio(session_id, segment_id):
        pcm = request.get_data()
        if len(pcm) % 2:
            return jsonify(ok=False, error="Audio must be 16-bit PCM."), 400
        speaker_service.append_audio(session_id, segment_id, pcm)
        return jsonify(ok=True)

    @app.post("/speaker/sessions/<session_id>/identify")
    def identify_speakers(session_id):
        payload = request.get_json(silent=True) or {}
        segments = payload.get("segments")
        if not isinstance(segments, list) or not all(
            isinstance(segment, int) for segment in segments
        ):
            return jsonify(ok=False, error="segments must be a list of IDs."), 400
        result = speaker_service.identify(session_id, segments)
        app.logger.info("speakers: %s", result["speakers"])
        return jsonify(result)

    @app.post("/speaker/sessions/<session_id>/end")
    def end_speaker_session(session_id):
        result = speaker_service.end_session(session_id)
        app.logger.info("speaker learning: %s", result)
        return jsonify(result)

    @app.errorhandler(404)
    def not_found(_):
        return jsonify(ok=False, error="Not found."), 404

    @app.errorhandler(405)
    def method_not_allowed(_):
        return jsonify(ok=False, error="Method not allowed."), 405

    @app.errorhandler(500)
    def internal_error(error):
        app.logger.exception("Unhandled server error: %s", error)
        return jsonify(ok=False, error="Internal server error."), 500

    return app


if __name__ == "__main__":
    logging.basicConfig(
        level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s"
    )

    app = create_app()
    scheduler = app.extensions["scheduler"]
    scheduler.start()

    print(f"Tool server listening on http://{HOST}:{PORT}", flush=True)

    try:
        app.run(host=HOST, port=PORT, threaded=True, debug=False, use_reloader=False)
    finally:
        scheduler.stop()
