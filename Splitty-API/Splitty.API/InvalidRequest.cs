using Microsoft.AspNetCore.Mvc;
using Splitty.DTO.Response;

namespace Splitty.API;

/// <summary>
/// The answer to a request model validation refuses: an <see cref="ErrorResponse"/> like every
/// other refusal, with the <c>errors</c> these answers had before it for clients that read them.
/// </summary>
public static class InvalidRequest
{
    public static IActionResult Answer(ActionContext context)
    {
        var errors = new ValidationProblemDetails(context.ModelState).Errors;

        // The JSON reader's errors are keyed by path, or by nothing for an empty body, and name
        // types and byte positions. The others are written for people.
        var unreadable = errors.Keys.Any(key => key == "" || key.StartsWith('$'));

        return new BadRequestObjectResult(new ErrorResponse
        {
            StatusCode = StatusCodes.Status400BadRequest,
            Message = unreadable
                ? "The request is not valid."
                : string.Join(" ", errors.Values.SelectMany(messages => messages)),
            TraceId = context.HttpContext.TraceIdentifier,
            Errors = errors
        });
    }
}
